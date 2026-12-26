//! What it takes to run a wave an invocation a lane (each lane its own copy of the scalar state) where the
//! wave's lanes meet: which compares must give the whole wave's mask, which lane reads read what every lane
//! holds alike, and which blocks all lanes then run together. For single-wave compute programs whose lanes
//! part only over work that is each lane's own (`translate::lane_plan`).

use crate::uniform::{Cfg, Dep, Uniformity};
use crate::{bits, wavemask, Enc, Ext, HashSet, Inst, OP_EXEC_LO, OP_VCC_LO, OP_VGPR0};
use std::collections::BTreeSet;

/// VGPRs, as bits.
type Regs = [u64; 4];

/// The state before an instruction (at a join: what holds on every way there).
#[derive(Clone, Copy, PartialEq)]
struct State {
    dep: Dep,
    /// VGPRs that hold one value in all lanes, and in all lanes EXEC enables.
    all: Regs,
    active: Regs,
    /// EXEC holds every lane; an invocation here has its own lane's bit.
    full: bool,
    present: bool,
    /// Scalar pairs (by their first register) that hold every lane's bit.
    ones: u128,
    /// The program writes no buffer: a load gives every lane the same.
    fixed: bool,
}

fn get(r: &Regs, v: u16) -> bool {
    r[v as usize / 64] >> (v % 64) & 1 != 0
}

fn put(r: &mut Regs, v: u16, on: bool) {
    if v < 256 {
        let (w, b) = (v as usize / 64, 1u64 << (v % 64));
        r[w] = if on { r[w] | b } else { r[w] & !b };
    }
}

fn is_exec(r: u16) -> bool {
    r == OP_EXEC_LO || r == OP_EXEC_LO + 1
}

/// The sources of a VALU instruction (no DPP).
fn sources(i: &Inst) -> Option<Vec<u16>> {
    match (i.enc, i.ext) {
        (Enc::Vop3, _) => Some(match crate::vop3_kind(i.op) {
            crate::Vop3Kind::FromVop1 => vec![i.src(0)],
            crate::Vop3Kind::FromVop2 => vec![i.src(0), i.src(1)],
            _ => vec![i.src(0), i.src(1), i.src(2)],
        }),
        (Enc::Vop1, Ext::None) => Some(vec![i.src(0)]),
        (Enc::Vop2, Ext::None) => Some(vec![i.src(0), i.src(1)]),
        (Enc::Vop1 | Enc::Vop2, Ext::Sdwa(d)) => {
            let reg = |code: u32, scalar: bool| if scalar { code as u16 } else { OP_VGPR0 + code as u16 };
            let mut v = vec![reg(bits(d, 0, 8), bits(d, 23, 1) != 0)];
            if i.enc == Enc::Vop2 {
                v.push(reg(bits(i.w0, 9, 8), bits(d, 31, 1) != 0));
            }
            // (Bytes the write leaves as they were.)
            if bits(d, 11, 2) == 2 {
                v.push(OP_VGPR0 + i.vdst());
            }
            Some(v)
        }
        _ => None,
    }
}

/// Whether an operand is one value in all enabled lanes.
fn one(op: u16, st: &State) -> bool {
    match op {
        0..=107 | crate::OP_M0 => !st.dep[op as usize],
        128..=248 | 255 => true,
        _ if op >= OP_VGPR0 => get(&st.active, op - OP_VGPR0),
        _ => false,
    }
}

/// Whether an instruction's VGPR result is one value in all enabled lanes: a lane-local operation, or a read of
/// LDS or a buffer, on such values. (`Some(n)`: `n` registers from its destination on.)
fn alike(i: &Inst, st: &State) -> Option<u16> {
    let name = i.base_name()?;
    let one = |op: u16| one(op, st);
    match i.enc {
        Enc::Vop1 | Enc::Vop2 | Enc::Vop3 => {
            let other = ["v_cmp", "v_cndmask", "v_addc", "v_subb", "v_readlane", "v_readfirstlane", "v_writelane", "v_permlane", "v_movrel", "v_swap", "v_mbcnt", "v_div_", "v_interp"];
            if name.contains("64") || name.contains("_co_") || other.iter().any(|p| name.starts_with(p)) || (i.enc == Enc::Vop3 && i.is_vop3b()) {
                return None;
            }
            let own = name.starts_with("v_mac_") || name.starts_with("v_fmac_");
            (sources(i)?.into_iter().all(one) && (!own || one(OP_VGPR0 + i.vdst()))).then_some(1)
        }
        Enc::Ds if !i.ds_gds() && name == "ds_read_b32" => one(OP_VGPR0 + i.ds_addr()).then_some(1),
        Enc::Mubuf if name.starts_with("buffer_load_") && !name.contains("d16") && bits(i.w0, 14, 1) == 0 && bits(i.w0, 16, 1) == 0 && bits(i.w1, 23, 1) == 0 => {
            // (Not globally coherent, to LDS nor with a fault word: a plain read.)
            let regs = i.buf_idxen() as u16 + i.buf_offen() as u16;
            let n = [("xyzw", 4), ("xyz", 3), ("xy", 2), ("x4", 4), ("x3", 3), ("x2", 2)].iter().find(|p| name.ends_with(p.0)).map_or(1, |p| p.1);
            (st.fixed && one(i.buf_soffset()) && (0..4).all(|k| one(i.buf_srsrc() + k)) && (0..regs).all(|k| one(OP_VGPR0 + i.buf_vaddr() + k))).then_some(n)
        }
        _ => None,
    }
}

/// Registers from its destination on an instruction may write (more, where it is not known).
fn written(i: &Inst) -> Option<(u16, u16)> {
    let name = i.base_name().unwrap_or("");
    match i.enc {
        Enc::Sop1 | Enc::Sop2 | Enc::Sopc | Enc::Sopk | Enc::Sopp | Enc::Smem | Enc::Vopc | Enc::Exp => None,
        Enc::Vop3 if crate::vop3_kind(i.op) == crate::Vop3Kind::FromVopc => None,
        _ if name.starts_with("v_readlane") || name.starts_with("v_readfirstlane") => None,
        _ if name.starts_with("v_movrel") || name.starts_with("v_swap") => Some((0, 256)),
        Enc::Vop1 | Enc::Vop2 | Enc::Vop3 | Enc::Vop3p => Some((i.vdst(), if name.contains("64") || name.contains("sad") { 4 } else { 1 })),
        Enc::Ds if name.starts_with("ds_write") => None,
        Enc::Mubuf | Enc::Mtbuf | Enc::Mimg if name.contains("store") => None,
        _ => Some((i.vdst(), 5)),
    }
}

fn step(st: &mut State, i: &Inst, ballots: &HashSet<u32>) {
    let name = i.base_name().unwrap_or("");
    let whole = alike(i, st);
    // The value in all lanes: made with every lane enabled.
    let all = st.full && whole.is_some();
    if let Some((d, n)) = written(i) {
        for v in d..d.saturating_add(n).min(256) {
            let on = whole.is_some_and(|w| v < d + w);
            put(&mut st.active, v, on);
            put(&mut st.all, v, on && all);
        }
    }
    let saves = i.enc == Enc::Sop1 && (name.contains("saveexec") || name.contains("wrexec"));
    let scalar = matches!(i.enc, Enc::Sop1 | Enc::Sop2) && !name.starts_with("s_setpc");
    // Whether a scalar source holds every lane's bit.
    let ones = |op: u16| op == 193 || op == OP_EXEC_LO && st.full || op < 128 && st.ones >> op & 1 != 0;
    let (src, was_full) = (if scalar { ones(i.ssrc0()) } else { false }, st.full);
    for d in wavemask::effects(i, true).defs.into_iter().filter(|&d| d < 126) {
        st.ones &= !(1u128 << d | if d > 0 { 1u128 << (d - 1) } else { 0 });
    }
    if scalar && i.sdst() < 126 && (name == "s_mov_b64" && src || saves && was_full) {
        st.ones |= 1u128 << i.sdst();
    }
    if name.starts_with("v_cmpx") || name == "s_and_saveexec_b64" || scalar && i.sdst() == OP_EXEC_LO && matches!(name, "s_and_b64" | "s_andn2_b64") && is_exec(i.ssrc0()) {
        // Lanes turned off.
        (st.full, st.present) = (false, false);
    } else if scalar && (is_exec(i.sdst()) || saves) {
        st.active = st.all;
        let on = name == "s_mov_b64" && src || name == "s_orn2_saveexec_b64" && (src || i.ssrc0() == OP_EXEC_LO);
        (st.full, st.present) = (on, on);
    }
    crate::uniform::step(&mut st.dep, i, ballots);
}

/// Pcs of the lane reads (v_readfirstlane, v_readlane) of a VGPR that holds one value in every lane the read may
/// take it from and in the invocation's own: its own copy is what the hardware reads. And of the compares of such
/// values, whose bits are the same in every lane here (`same`: `ballots` and those).
fn alike_reads(code: &[Inst], ballots: &HashSet<u32>, wave: &HashSet<u32>) -> (BTreeSet<u32>, HashSet<u32>) {
    let mut same = ballots.clone();
    loop {
        let (reads, compares) = alike_once(code, &same, wave);
        let n = same.len();
        same.extend(compares);
        if same.len() == n {
            return (reads, same);
        }
    }
}

/// The state at each block's head (None: never run).
fn flow(code: &[Inst], cfg: &Cfg, ballots: &HashSet<u32>, wave: &HashSet<u32>) -> Vec<Option<State>> {
    let nb = cfg.starts.len();
    let mut entry: Vec<Option<State>> = vec![None; nb];
    let fixed = !code.iter().any(|i| matches!(i.enc, Enc::Mubuf | Enc::Mtbuf | Enc::Flat) && i.base_name().is_some_and(|n| n.contains("store") || n.contains("atomic")));
    // (A lane the group does not have is no invocation: at the start all there are run.)
    entry[0] = Some(State { dep: [false; 129], all: [0; 4], active: [0; 4], full: true, present: true, ones: 0, fixed });
    let mut changed = true;
    while changed {
        changed = false;
        for b in 0..nb {
            let Some(mut st) = entry[b] else { continue };
            for i in &code[cfg.starts[b]..cfg.end(b)] {
                step(&mut st, i, ballots);
            }
            let last = &code[cfg.end(b) - 1];
            for &s in &cfg.succ[b] {
                if s == cfg.exit() {
                    continue;
                }
                let mut to = st;
                // (Past the branch over a region no lane runs: this lane runs it, where the lane itself decided it.)
                let taken = last.branch_target().is_some_and(|t| code[cfg.starts[s]].pc == t);
                to.present |= !wave.contains(&last.pc) && matches!((last.name(), taken), (Some("s_cbranch_execz"), false) | (Some("s_cbranch_execnz"), true));
                let new = match entry[s] {
                    None => to,
                    Some(o) => {
                        let mut n = o;
                        for k in 0..129 {
                            n.dep[k] |= to.dep[k];
                        }
                        for k in 0..4 {
                            n.all[k] &= to.all[k];
                            n.active[k] &= to.active[k];
                        }
                        n.full &= to.full;
                        n.present &= to.present;
                        n.ones &= to.ones;
                        n
                    }
                };
                if entry[s] != Some(new) {
                    entry[s] = Some(new);
                    changed = true;
                }
            }
        }
    }
    entry
}

/// The scalar pairs (both bits of each) that hold every lane's bit behind the instruction `at`, EXEC among them.
fn whole_masks(code: &[Inst], cfg: &Cfg, at: usize) -> u128 {
    let none = HashSet::default();
    let b = cfg.starts.partition_point(|&s| s <= at) - 1;
    let Some(mut st) = flow(code, cfg, &none, &none)[b] else { return 0 };
    for i in &code[cfg.starts[b]..=at] {
        step(&mut st, i, &none);
    }
    st.ones | st.ones << 1 | if st.full { 3u128 << OP_EXEC_LO } else { 0 }
}

fn alike_once(code: &[Inst], ballots: &HashSet<u32>, wave: &HashSet<u32>) -> (BTreeSet<u32>, Vec<u32>) {
    let mut out = BTreeSet::new();
    let mut compares = Vec::new();
    if code.is_empty() {
        return (out, compares);
    }
    let cfg = Cfg::new(code);
    let nb = cfg.starts.len();
    let entry = flow(code, &cfg, ballots, wave);
    for b in 0..nb {
        let Some(mut st) = entry[b] else { continue };
        for i in &code[cfg.starts[b]..cfg.end(b)] {
            let first = i.base_name() == Some("v_readfirstlane_b32");
            if (first || i.base_name() == Some("v_readlane_b32")) && matches!(i.ext, Ext::None) && i.src(0) >= OP_VGPR0 {
                let v = i.src(0) - OP_VGPR0;
                if get(&st.all, v) || first && get(&st.active, v) && (st.full || st.present) {
                    out.insert(i.pc);
                }
            }
            if compare_dst(i).is_some() && (st.full || st.present) && compared(i).is_some_and(|s| s.into_iter().all(|op| one(op, &st))) {
                compares.push(i.pc);
            }
            step(&mut st, i, ballots);
        }
    }
    (out, compares)
}

/// The sources of a compare of 32-bit values.
fn compared(i: &Inst) -> Option<Vec<u16>> {
    if i.base_name()?.contains("64") {
        return None;
    }
    match i.ext {
        Ext::None => Some(vec![i.src(0), i.src(1)]),
        Ext::Sdwa(d) => {
            let reg = |code: u32, scalar: bool| if scalar { code as u16 } else { OP_VGPR0 + code as u16 };
            Some(vec![reg(bits(d, 0, 8), bits(d, 23, 1) != 0), reg(bits(i.w0, 9, 8), bits(d, 31, 1) != 0)])
        }
        _ => None,
    }
}

/// The register a lane-by-lane selector or carry-in is read from.
fn selector(i: &Inst) -> Option<u16> {
    let name = i.base_name()?;
    let takes = ["v_cndmask", "v_addc", "v_subb", "v_add_co_ci", "v_sub_co_ci", "v_subrev_co_ci"].iter().any(|p| name.starts_with(p));
    match i.enc {
        Enc::Vop2 if takes => Some(OP_VCC_LO),
        Enc::Vop3 if takes => Some(i.src(2)),
        Enc::Vop3 if name.starts_with("v_div_fmas") => Some(OP_VCC_LO),
        _ => None,
    }
}

/// Whether the whole mask the compare at `code[at]` writes is read as a number or against zero only, on every way
/// from it: never lane by lane, nor joined with other masks, which hold each invocation's own bit alone.
fn read_whole_only(code: &[Inst], at: usize) -> bool {
    let Some(d) = compare_dst(&code[at]) else { return false };
    let index: crate::HashMap<u32, usize> = code.iter().enumerate().map(|(k, i)| (i.pc, k)).collect();
    let mut seen: HashSet<(usize, u8)> = HashSet::default();
    let mut todo = vec![(at + 1, 3u8)];
    while let Some((mut k, mut live)) = todo.pop() {
        while k < code.len() && live != 0 && seen.insert((k, live)) {
            let i = &code[k];
            let mine = |r: usize| (r == d as usize && live & 1 != 0) || (r == d as usize + 1 && live & 2 != 0);
            if selector(i).is_some_and(|s| mine(s as usize) || mine(s as usize + 1)) {
                return false;
            }
            let fx = wavemask::effects(i, true);
            if fx.prop.iter().any(|&(s, _)| mine(s)) {
                return false;
            }
            for &r in &fx.defs {
                if r == d as usize {
                    live &= !1;
                } else if r == d as usize + 1 {
                    live &= !2;
                }
            }
            if i.is_endpgm() {
                break;
            }
            if let Some(t) = i.branch_target() {
                let Some(&j) = index.get(&t) else { return false };
                todo.push((j, live));
                if i.name() == Some("s_branch") {
                    break;
                }
            }
            k += 1;
        }
    }
    true
}

/// The mask register pair a plain compare writes.
fn compare_dst(i: &Inst) -> Option<u16> {
    let name = i.base_name()?;
    if !name.starts_with("v_cmp_") {
        return None;
    }
    match i.enc {
        Enc::Vopc => Some(i.sdwa_sdst().unwrap_or(OP_VCC_LO)),
        Enc::Vop3 => Some(i.vdst()),
        _ => None,
    }
}

/// The lane mask a conditional branch asks for any lane of (its first register), and whether SCC set says there is none.
fn asked(code: &[Inst], branch: usize, start: usize) -> Option<(u16, bool)> {
    match code[branch].name()? {
        "s_cbranch_execz" | "s_cbranch_execnz" => return Some((OP_EXEC_LO, false)),
        "s_cbranch_vccz" | "s_cbranch_vccnz" => return Some((OP_VCC_LO, false)),
        "s_cbranch_scc0" | "s_cbranch_scc1" => {}
        _ => return None,
    }
    let at = (start..branch).rev().find(|&k| wavemask::effects(&code[k], true).defs.contains(&128))?;
    let c = &code[at];
    let name = c.base_name()?;
    let (reg, none) = match c.enc {
        Enc::Sopc if matches!(name, "s_cmp_lg_u64" | "s_cmp_eq_u64") && c.ssrc1() == 128 => (c.ssrc0(), name == "s_cmp_eq_u64"),
        Enc::Sop1 if name.ends_with("_saveexec_b64") => (OP_EXEC_LO, false),
        Enc::Sop1 if name == "s_not_b64" => (c.sdst(), false),
        Enc::Sop2 if name.ends_with("_b64") && ["s_and", "s_or", "s_xor", "s_nand", "s_nor", "s_xnor"].iter().any(|p| name.starts_with(p)) => (c.sdst(), false),
        _ => return None,
    };
    let kept = (at + 1..branch).all(|k| !wavemask::effects(&code[k], true).defs.iter().any(|&r| r == reg as usize || r == reg as usize + 1));
    (reg < 127 && kept).then_some((reg, none))
}

/// Whether a scalar register (EXEC and SCC aside) written where only some invocations go is read where all meet
/// again: those that did not go hold its old value.
fn scalars_escape(code: &[Inst], u: &Uniformity) -> Option<String> {
    let cfg = Cfg::new(code);
    let live = wavemask::live_in(code, true, &|i| selector(i));
    let nb = cfg.starts.len();
    // Registers written since the last block all run, over each way.
    let mut dirty: Vec<[bool; 129]> = vec![[false; 129]; nb];
    let mut changed = true;
    while changed {
        changed = false;
        for b in 0..nb {
            if u.uniform[b] {
                continue;
            }
            let mut d = dirty[b];
            // (M0 kept in a register and put back in the same block, around a spill: as it was.)
            let mut kept: Option<(u16, bool)> = None;
            for i in &code[cfg.starts[b]..cfg.end(b)] {
                let mov = i.name() == Some("s_mov_b32");
                if let (true, crate::OP_M0, Some((r, was))) = (mov, i.sdst(), kept.filter(|k| k.0 == i.ssrc0())) {
                    let _ = r;
                    d[crate::OP_M0 as usize] = was;
                    continue;
                }
                for r in wavemask::effects(i, true).defs {
                    d[r] = true;
                    kept = kept.filter(|k| k.0 as usize != r);
                }
                if mov && i.ssrc0() == crate::OP_M0 {
                    kept = Some((i.sdst(), d[crate::OP_M0 as usize]));
                }
            }
            for &s in &cfg.succ[b] {
                if s == cfg.exit() {
                    continue;
                }
                for r in 0..126 {
                    if d[r] && !dirty[s][r] {
                        dirty[s][r] = true;
                        changed = true;
                    }
                }
            }
        }
    }
    (0..nb).filter(|&b| u.uniform[b]).find_map(|b| (0..126).find(|&r| dirty[b][r] && live[b][r]).map(|r| format!("{:#x}: s{r} written where only some lanes go", code[cfg.starts[b]].pc)))
}

/// Whether an instruction may read VGPR `v`.
fn may_read(i: &Inst, v: u16) -> bool {
    let name = i.base_name().unwrap_or("");
    let wide = |r: u16| r == OP_VGPR0 + v || name.contains("64") && r + 1 == OP_VGPR0 + v;
    match i.enc {
        Enc::Sop1 | Enc::Sop2 | Enc::Sopc | Enc::Sopk | Enc::Sopp | Enc::Smem => false,
        Enc::Vop3 | Enc::Vop3p => (0..3).any(|k| wide(i.src(k))) || name.contains("mac") && i.vdst() == v,
        Enc::Vop1 | Enc::Vop2 | Enc::Vopc => {
            let second = i.enc != Enc::Vop1;
            match i.ext {
                Ext::None => wide(i.src(0)) || second && wide(i.src(1)) || name.contains("mac") && i.vdst() == v,
                Ext::Sdwa(d) => bits(d, 0, 8) as u16 == v && bits(d, 23, 1) == 0 || second && bits(i.w0, 9, 8) as u16 == v && bits(d, 31, 1) == 0 || i.enc != Enc::Vopc && i.vdst() == v && (name.contains("mac") || bits(d, 11, 2) == 2),
                Ext::Dpp16(d) | Ext::Dpp8(d, _) => bits(d, 0, 8) as u16 == v || second && bits(i.w0, 9, 8) as u16 == v || i.vdst() == v,
            }
        }
        // (Addresses and data: any register field, with what may follow it.)
        _ => (0..4).map(|k| bits(i.w1, 8 * k, 8) as u16).any(|b| b <= v && v < b + 13) || i.nsa.iter().any(|&n| n != 0) && i.nsa.contains(&(v.min(255) as u8)),
    }
}

/// Whether VGPR `v` as the instruction at `pc` leaves it may be read before it is written again, the instructions `but` aside.
pub(crate) fn read_after(code: &[Inst], pc: u32, v: u16, but: &[u32]) -> bool {
    let index: crate::HashMap<u32, usize> = code.iter().enumerate().map(|(k, i)| (i.pc, k)).collect();
    let mut seen: HashSet<usize> = HashSet::default();
    let mut todo = vec![index[&pc] + 1];
    while let Some(mut k) = todo.pop() {
        while k < code.len() && seen.insert(k) {
            let i = &code[k];
            if !but.contains(&i.pc) && may_read(i, v) {
                return true;
            }
            let one = matches!(i.enc, Enc::Vop1 | Enc::Vop2 | Enc::Vop3) && matches!(i.ext, Ext::None | Ext::Sdwa(_));
            if one && written(i) == Some((v, 1)) || i.is_endpgm() {
                break;
            }
            if let Some(t) = i.branch_target() {
                let Some(&j) = index.get(&t) else { return true };
                todo.push(j);
                if i.name() == Some("s_branch") {
                    break;
                }
            }
            k += 1;
        }
    }
    false
}

/// The VGPRs a memory access writes whole in the lanes EXEC has (None: not known to).
fn loaded(i: &Inst) -> Option<(u16, u16)> {
    let name = i.base_name().unwrap_or("");
    if name.contains("d16") {
        return None;
    }
    let n = match i.enc {
        Enc::Mubuf | Enc::Mtbuf if name.contains("_load_") && bits(i.w1, 23, 1) == 0 => units(name)?,
        Enc::Mimg if ["image_load", "image_sample", "image_get_resinfo"].iter().any(|p| name.starts_with(p)) && !i.mimg_d16() && bits(i.w0, 16, 2) == 0 => i.mimg_dmask().count_ones() as u16,
        Enc::Ds => match name {
            "ds_read_b32" => 1,
            "ds_read_b64" | "ds_read2_b32" => 2,
            _ => return None,
        },
        _ => return None,
    };
    Some((i.vdst(), n))
}

/// The dwords of a buffer access of whole ones, by its name.
fn units(name: &str) -> Option<u16> {
    let tail = name.rsplit('_').next()?;
    Some(match tail {
        "dword" | "x" => 1,
        "dwordx2" | "xy" => 2,
        "dwordx3" | "xyz" => 3,
        "dwordx4" | "xyzw" => 4,
        _ => return None,
    })
}

/// `may_read` with the memory accesses' own operands where they are known: a load's data is only written, and a
/// register field an access does not have reads nothing.
fn reads(i: &Inst, v: u16) -> bool {
    let field = |k: u32| bits(i.w1, 8 * k, 8) as u16;
    let at = |b: u16, n: u16| b <= v && v < b + n;
    let name = i.base_name().unwrap_or("");
    let store = !name.contains("d16") && name.contains("_store_");
    match i.enc {
        Enc::Ds => match name {
            "ds_read_b32" | "ds_read_b64" | "ds_read2_b32" => at(field(0), 1),
            "ds_write_b32" => at(field(0), 1) || at(field(1), 1),
            "ds_write_b64" => at(field(0), 1) || at(field(1), 2),
            "ds_write2_b32" => at(field(0), 1) || at(field(1), 1) || at(field(2), 1),
            _ => may_read(i, v),
        },
        Enc::Mubuf | Enc::Mtbuf if loaded(i).is_some() || store && units(name).is_some() => {
            at(field(0), (bits(i.w0, 12, 1) + bits(i.w0, 13, 1)) as u16) || store && at(field(1), units(name).unwrap_or(4))
        }
        // (Its first address and those after it, as many as its shape has, or those it names one by one.)
        Enc::Mimg if loaded(i).is_some() || matches!(name, "image_store" | "image_store_mip") && !i.mimg_d16() => {
            let listed = i.nsa.iter().any(|&n| n != 0);
            let shape = [1, 2, 3, 3, 2, 3, 3, 4][i.mimg_dim() as usize & 7];
            let n = match name {
                _ if listed => 1,
                "image_load" | "image_store" => shape,
                "image_load_mip" | "image_store_mip" => shape + 1,
                "image_get_resinfo" => 1,
                _ => 13,
            };
            let data = name.starts_with("image_store");
            at(field(0), n) || listed && i.nsa.contains(&(v.min(255) as u8)) || data && at(field(1), i.mimg_dmask().count_ones() as u16)
        }
        _ => may_read(i, v),
    }
}

/// What `stale_read` knows of the lane masks in scalar registers: those of lanes that have all written the register again, those
/// whose other lanes have, and those within EXEC.
#[derive(Clone, Copy, PartialEq)]
struct Fresh {
    of: u128,
    but: u128,
    within: u128,
}

impl Fresh {
    fn pair(set: u128, r: u16) -> bool {
        r < 127 && set >> r & 3 == 3
    }

    /// After a scalar or compare instruction.
    fn after(self, i: &Inst) -> Fresh {
        let name = i.base_name().unwrap_or("");
        if name.starts_with("v_cmpx") {
            // (EXEC only loses lanes: its others are more, those within it unknown.)
            let exec = 3u128 << OP_EXEC_LO;
            return Fresh { of: self.of, but: self.but & !exec, within: exec };
        }
        // Each mask's: all its lanes have written again; its other lanes have; it is within EXEC.
        let known = |r: u16| match r {
            128 => (true, false, true),
            193 => (false, true, false),
            _ => (Self::pair(self.of, r), Self::pair(self.but, r), Self::pair(self.within, r)),
        };
        let exec = known(OP_EXEC_LO);
        let (exec, wide) = ((exec.0, exec.1, true), name.ends_with("_b64"));
        let not = |a: (bool, bool, bool)| (a.1, a.0, false);
        let and = |a: (bool, bool, bool), b: (bool, bool, bool)| (a.0 || b.0, a.1 && b.1, a.2 || b.2);
        let or = |a: (bool, bool, bool), b: (bool, bool, bool)| (a.0 && b.0, a.1 || b.1, a.2 && b.2);
        let mut out = self;
        let mut touched = wavemask::effects(i, true).defs;
        touched.retain(|&d| d < 128);
        for d in touched {
            out.of &= !(1u128 << d);
            out.but &= !(1u128 << d);
            out.within &= !(1u128 << d);
        }
        let mut give = |d: u16, k: (bool, bool, bool)| {
            if d < 127 {
                for (set, on) in [(&mut out.of, k.0), (&mut out.but, k.1), (&mut out.within, k.2)] {
                    *set = if on { *set | 3u128 << d } else { *set & !(3u128 << d) };
                }
            }
        };
        let op = name.trim_end_matches("_b64");
        let mut newly = None;
        match i.enc {
            Enc::Sop1 if wide => {
                let a = known(i.ssrc0());
                let to = match op {
                    "s_and_saveexec" => Some(and(a, exec)),
                    "s_or_saveexec" => Some(or(a, exec)),
                    "s_andn2_saveexec" => Some(and(a, not(exec))),
                    "s_andn1_saveexec" => Some(and(not(a), exec)),
                    "s_orn2_saveexec" => Some(or(a, not(exec))),
                    _ => None,
                };
                if let Some(e) = to {
                    give(i.sdst(), exec);
                    newly = Some(e);
                } else if op == "s_mov" || op == "s_not" {
                    let k = if op == "s_mov" { a } else { not(a) };
                    if i.sdst() == OP_EXEC_LO {
                        newly = Some(k);
                    } else {
                        give(i.sdst(), k);
                    }
                }
            }
            Enc::Sop2 if wide => {
                let (a, b) = (known(i.ssrc0()), known(i.ssrc1()));
                let k = match op {
                    "s_and" => Some(and(a, b)),
                    "s_or" => Some(or(a, b)),
                    "s_andn2" => Some(and(a, not(b))),
                    "s_orn2" => Some(or(a, not(b))),
                    "s_cselect" => Some((a.0 && b.0, a.1 && b.1, a.2 && b.2)),
                    _ => None,
                };
                match k {
                    Some(k) if i.sdst() == OP_EXEC_LO => newly = Some(k),
                    Some(k) => give(i.sdst(), k),
                    None => {}
                }
            }
            _ => {
                if let Some(d) = compare_dst(i) {
                    give(d, (exec.0, false, true));
                }
            }
        }
        if wavemask::effects(i, true).defs.iter().any(|&d| d == OP_EXEC_LO as usize || d == OP_EXEC_LO as usize + 1) {
            // (A new EXEC: only itself is known to lie within it, and what it was made from by a move.)
            out.within = 3u128 << OP_EXEC_LO;
            let k = newly.unwrap_or((false, false, true));
            for (set, on) in [(&mut out.of, k.0), (&mut out.but, k.1)] {
                *set = if on { *set | 3u128 << OP_EXEC_LO } else { *set & !(3u128 << OP_EXEC_LO) };
            }
            if name == "s_mov_b64" && i.ssrc0() < 127 {
                out.within |= 3u128 << i.ssrc0();
            }
        }
        out
    }
}

/// `read_after` lane by lane: where a lane may read VGPR `v` as the instruction at `pc` left it. A lane that wrote it again
/// reads its own: known by which masks hold only such lanes, a write under EXEC making all masks within EXEC so, and a
/// write under a mask whose other lanes have written before ending the matter.
pub(crate) fn stale_read(code: &[Inst], pc: u32, v: u16, but: &[u32]) -> Option<u32> {
    let cfg = Cfg::new(code);
    let Some(from) = code.iter().position(|i| i.pc == pc) else { return Some(pc) };
    let exec = 3u128 << OP_EXEC_LO;
    let mut entry: Vec<Option<Fresh>> = vec![None; cfg.starts.len()];
    // (The block of `pc` first from behind it, then blocks from their heads.)
    let mut todo = vec![(cfg.starts.partition_point(|&s| s <= from) - 1, Some(Fresh { of: 0, but: whole_masks(code, &cfg, from), within: exec }))];
    while let Some((b, begin)) = todo.pop() {
        let (mut st, first) = match begin {
            Some(st) => (st, from + 1),
            None => (entry[b].unwrap(), cfg.starts[b]),
        };
        let mut over = false;
        for i in &code[first..cfg.end(b)] {
            let fresh = Fresh::pair(st.of, OP_EXEC_LO);
            let other = crate::cross_lane(i) && !(matches!(i.ext, Ext::Dpp16(d) if bits(d, 18, 1) == 0) && !i.base_name().is_some_and(|n| n.starts_with("v_permlane")));
            if !but.contains(&i.pc) && reads(i, v) && (!fresh || other) {
                return Some(i.pc);
            }
            let vop = matches!(i.enc, Enc::Vop1 | Enc::Vop2 | Enc::Vop3) && matches!(i.ext, Ext::None | Ext::Sdwa(_));
            let partly = matches!(i.ext, Ext::Sdwa(d) if bits(d, 8, 3) != 6);
            let whole = vop && !partly && !i.base_name().is_some_and(|n| n.starts_with("v_writelane")) && written(i) == Some((v, 1)) || loaded(i).is_some_and(|(d, n)| d <= v && v < d + n);
            if whole {
                if Fresh::pair(st.but, OP_EXEC_LO) {
                    over = true;
                    break;
                }
                st.of |= st.within | exec;
            }
            st = st.after(i);
        }
        if over {
            continue;
        }
        let last = &code[cfg.end(b) - 1];
        for &s in &cfg.succ[b] {
            if s == cfg.exit() {
                continue;
            }
            let mut to = st;
            // (No lane on: EXEC and all within it are empty.)
            if last.name() == Some("s_cbranch_execz") && last.branch_target() == Some(code[cfg.starts[s]].pc) && cfg.succ[b].len() == 2 && cfg.succ[b][0] != cfg.succ[b][1] {
                to.of |= to.within | exec;
            }
            let new = match entry[s] {
                None => to,
                Some(o) => Fresh { of: o.of & to.of, but: o.but & to.but, within: o.within & to.within },
            };
            if entry[s] != Some(new) {
                entry[s] = Some(new);
                todo.push((s, None));
            }
        }
    }
    None
}

/// The scalar registers all of whose bits belong to lanes that came into a region (`leaves_alone`), after `i`.
fn within(st: u128, i: &Inst) -> u128 {
    let name = i.base_name().unwrap_or("");
    let wide = name.ends_with("_b64");
    let one = |op: u16| op == 128 || op < 128 && st >> op & 1 != 0;
    let has = |op: u16| one(op) && (!wide || op == 128 || one(op + 1));
    let exec = has(OP_EXEC_LO) && one(OP_EXEC_LO + 1);
    let mut out = st;
    for d in wavemask::effects(i, true).defs.into_iter().filter(|&d| d < 128) {
        out &= !(1u128 << d);
    }
    let mut give = |d: u16, on: bool| {
        if on && d < 127 {
            out |= if wide { 3u128 } else { 1 } << d;
        }
    };
    let op = name.trim_end_matches("_b64").trim_end_matches("_b32");
    match i.enc {
        Enc::Sop1 | Enc::Sop2 => {
            let (a, b) = (has(i.ssrc0()), i.enc == Enc::Sop2 && has(i.ssrc1()));
            // (EXEC after a save, and what is saved: EXEC as it was.)
            let saved = match op {
                "s_and_saveexec" => Some(a || exec),
                "s_or_saveexec" | "s_xor_saveexec" => Some(a && exec),
                "s_andn2_saveexec" => Some(a),
                "s_andn1_saveexec" => Some(exec),
                _ if op.contains("saveexec") || op.contains("wrexec") => Some(false),
                _ => None,
            };
            if let Some(on) = saved {
                give(i.sdst(), exec);
                give(OP_EXEC_LO, on);
            } else {
                give(i.sdst(), match op {
                    "s_mov" | "s_andn2" => a,
                    "s_and" => a || b,
                    "s_or" | "s_xor" | "s_cselect" => a && b,
                    _ => false,
                });
            }
        }
        // (A compare leaves the bits of lanes EXEC masks off clear; v_cmpx only clears bits of EXEC.)
        _ if name.starts_with("v_cmpx") => out = st,
        _ => {
            if let (Some(d), true) = (compare_dst(i), exec) {
                out |= 3u128 << d;
            }
        }
    }
    out
}

/// Whether a lane with nothing to do in the region the branch `at` skips (`s_cbranch_execz`, its own EXEC bit clear)
/// may go past it alone, though the lanes meet there: nothing there tells a lane that is gone from one that is there
/// with its EXEC bit clear. That holds while EXEC only ever holds lanes that came in, for ballots, for reads of other
/// lanes by DPP (those of a lane EXEC masks off give none) and for v_readfirstlane; and for the reductions `joins`
/// (all their instructions), into which a lane masked off puts nothing.
fn leaves_alone(code: &[Inst], cfg: &Cfg, at: usize, ballots: &HashSet<u32>, own: &BTreeSet<u32>, joins: &HashSet<u32>) -> bool {
    let b = cfg.starts.partition_point(|&s| s <= at) - 1;
    let past = match (code[at].name(), code[at].branch_target()) {
        (Some("s_cbranch_execz"), Some(t)) if t > code[at].pc && at + 1 == cfg.end(b) => cfg.starts.iter().position(|&s| code[s].pc == t),
        _ => return false,
    };
    let Some(past) = past.filter(|&p| p != b + 1) else { return false };
    let nb = cfg.starts.len();
    let mut entry: Vec<Option<u128>> = vec![None; nb];
    if b + 1 >= nb {
        return false;
    }
    entry[b + 1] = Some(3u128 << OP_EXEC_LO);
    let mut work = vec![b + 1];
    while let Some(k) = work.pop() {
        let mut st = entry[k].unwrap_or(0);
        for i in &code[cfg.starts[k]..cfg.end(k)] {
            st = within(st, i);
        }
        for &s in cfg.succ[k].iter().filter(|&&s| s != past && s != cfg.exit()) {
            let new = entry[s].map_or(st, |o| o & st);
            if entry[s] != Some(new) {
                entry[s] = Some(new);
                work.push(s);
            }
        }
    }
    (0..nb).filter_map(|k| Some((k, entry[k]?))).all(|(k, mut st)| {
        code[cfg.starts[k]..cfg.end(k)].iter().all(|i| {
            let masked = st >> OP_EXEC_LO & 3 == 3;
            let name = i.base_name().unwrap_or("");
            let fine = if joins.contains(&i.pc) || own.contains(&i.pc) {
                true
            } else if ballots.contains(&i.pc) || name == "v_readfirstlane_b32" {
                masked
            } else if crate::cross_lane(i) {
                // (Bit 18: the value of a lane masked off too.)
                masked && matches!(i.ext, Ext::Dpp16(d) if bits(d, 18, 1) == 0) && !name.starts_with("v_permlane")
            } else {
                !(name == "s_barrier" || i.enc == Enc::Ds && ["append", "consume", "gws", "ordered"].iter().any(|n| name.contains(n)))
            };
            st = within(st, i);
            fine
        })
    })
}

pub struct Plan {
    /// Compares that give the whole wave's mask.
    pub ballots: HashSet<u32>,
    /// Lane reads of what every lane holds alike.
    pub own_reads: BTreeSet<u32>,
    pub uniformity: Uniformity,
    /// Branches the wave takes for all lanes when any of them asks (a mask against zero with those lanes still
    /// enabled), that each invocation decides by its own bit here: the lanes that did not ask skip work the hardware
    /// has them do. The same picture only where that work leaves them as they were.
    pub any: Vec<u32>,
    /// Branches decided for the wave, by whether any lane's bit is set: every lane goes along, those left out of EXEC with
    /// their own bit clear, so that the lanes can meet there.
    pub wave: HashSet<u32>,
    /// Branches past a region the lanes meet in that a lane with nothing to do there takes alone (`leaves_alone`).
    pub leave: HashSet<u32>,
    /// The lane mask each branch the lanes hold their own of asks (`asked`).
    pub asks: crate::HashMap<u32, (u16, bool)>,
}

/// A program's own number, of its instructions.
pub fn fingerprint(code: &[Inst]) -> u64 {
    code.iter().fold(0xcbf2_9ce4_8422_2325, |h, i| [i.pc, i.op as u32, i.w0, i.w1].iter().fold(h, |h, &w| (h ^ w as u64).wrapping_mul(0x100_0000_01b3)))
}

/// Whether a scalar pair written as a number (a constant, a load, a ballot's whole mask) is read as a lane mask: each
/// invocation holds its own lane's bit of a mask in bit 0, and would take the number's bit 0 for it (the capsule cull's
/// lane 0 alone, `s_not_b64 vcc, -2`, then stood for every lane, each adding the wave's count: cs bb4bbad1). The
/// constants the translator slices at each lane aside (`translate::native::mask_constants`, `exec_constant_slice`).
fn number_as_mask(code: &[Inst], ballots: &HashSet<u32>, asks: &crate::HashMap<u32, (u16, bool)>) -> Option<String> {
    #[derive(Clone, Copy, PartialEq)]
    enum Kind {
        Mask,
        Number,
        /// No lane, or all of them.
        Same,
    }
    let sliced = crate::translate::native::mask_constants(code, true);
    let set = |st: &mut u128, r: u16, n: u16, on: bool| {
        for k in (r..r + n).filter(|&k| k < 126) {
            *st = *st & !(1 << k) | (on as u128) << k;
        }
    };
    let pair = |st: u128, r: u16| if r < 126 && st >> r & 3 != 0 { Kind::Number } else { Kind::Mask };
    let kind = |st: u128, op: u16| match op {
        128 | 193 => Kind::Same,
        129..=255 => Kind::Number,
        _ => pair(st, op),
    };
    // One instruction: the registers holding numbers after it, or what it takes for a mask.
    let step = |st: &mut u128, i: &Inst| -> Result<(), String> {
        let name = i.base_name().unwrap_or("");
        let no = || Err(format!("{:#x}: {name} takes a number for a mask", i.pc));
        let fx = wavemask::effects(i, true);
        if selector(i).is_some_and(|s| pair(*st, s) == Kind::Number) || asks.get(&i.pc).is_some_and(|a| pair(*st, a.0) == Kind::Number) {
            return no();
        }
        let cut = sliced.get(&i.pc).copied().unwrap_or([None, None]);
        let of = |st: u128, k: usize, op: u16| if cut[k].is_some() { Kind::Mask } else { kind(st, op) };
        let mut to = None;
        match i.enc {
            Enc::Sop1 if name.contains("saveexec") || name.contains("wrexec") => {
                if kind(*st, i.ssrc0()) == Kind::Number {
                    return no();
                }
                to = Some(false);
            }
            Enc::Sop1 if matches!(name, "s_mov_b64" | "s_not_b64" | "s_cmov_b64") => {
                let number = of(*st, 0, i.ssrc0()) == Kind::Number;
                // (A constant moved into EXEC is sliced there.)
                if number && is_exec(i.sdst()) && !(name == "s_mov_b64" && i.ssrc0() > 128) {
                    return no();
                }
                to = Some(number || name == "s_cmov_b64" && pair(*st, i.sdst()) == Kind::Number);
            }
            Enc::Sop2 if name.ends_with("_b64") && ["s_and", "s_or", "s_xor", "s_nand", "s_nor", "s_xnor", "s_cselect"].iter().any(|p| name.starts_with(p)) => {
                let (a, b) = (of(*st, 0, i.ssrc0()), of(*st, 1, i.ssrc1()));
                let (number, mask) = (a == Kind::Number || b == Kind::Number, a == Kind::Mask || b == Kind::Mask);
                if number && (mask || is_exec(i.sdst())) {
                    return no();
                }
                to = Some(number);
            }
            Enc::Sop2 if name == "s_bfm_b64" && cut[0].is_some() => to = Some(false),
            Enc::Sop1 | Enc::Sop2 | Enc::Sopk if is_exec(i.sdst()) && !(name == "s_mov_b32" && i.ssrc0() > 128) => return no(),
            _ => {}
        }
        for &d in &fx.defs {
            set(st, d as u16, 1, to.unwrap_or(!fx.mask || ballots.contains(&i.pc)));
        }
        Ok(())
    };
    let cfg = Cfg::new(code);
    let mut entry: Vec<Option<u128>> = vec![None; cfg.starts.len()];
    entry[0] = Some(u128::MAX);
    let mut todo = vec![0];
    while let Some(b) = todo.pop() {
        let mut st = entry[b]?;
        for i in &code[cfg.starts[b]..cfg.end(b)] {
            if let Err(why) = step(&mut st, i) {
                return Some(why);
            }
        }
        for &s in cfg.succ[b].iter().filter(|&&s| s != cfg.exit()) {
            let new = entry[s].unwrap_or(0) | st;
            if entry[s] != Some(new) {
                entry[s] = Some(new);
                todo.push(s);
            }
        }
    }
    None
}

/// The plan of a single wave64 compute program, or why it has none: its lanes meet in code they may not all run, or
/// a mask is read both whole and lane by lane. `own_any`: what the wave does for all lanes when one asks leaves the
/// others as they were (`Plan::any`); else each such branch is decided for the wave.
/// `joins`: the instructions of the reductions translated as one operation of the lanes there, where a lane may go past
/// its lanes' joint work alone (`Plan::leave`).
pub fn plan(code: &[Inst], own_any: bool, joins: Option<&HashSet<u32>>) -> Result<Plan, String> {
    let index = |pc: u32| code.partition_point(|i| i.pc < pc);
    let ballots: HashSet<u32> = wavemask::mask_value_writes(code, true);
    if let Some(pc) = ballots.iter().find(|&&pc| !read_whole_only(code, index(pc))) {
        return Err(format!("{pc:#x}: a mask read whole and lane by lane"));
    }
    // (A scalar kept in a VGPR's lane and read back: each invocation has its own copy of it, `T::lane_slots`.)
    let slots: HashSet<(u16, u32)> = code.iter().filter_map(|i| i.const_lane_op()).filter(|o| o.0).map(|o| (o.1, o.2)).collect();
    let spilled: BTreeSet<u32> = code.iter().filter(|i| i.const_lane_op().is_some_and(|o| !o.0 && slots.contains(&(o.1, o.2)))).map(|i| i.pc).collect();
    let cfg = Cfg::new(code);
    let ask = |k: usize| asked(code, k, cfg.starts[cfg.starts.partition_point(|&s| s <= k) - 1]);
    let mut wave: HashSet<u32> = HashSet::default();
    let mut leave: HashSet<u32> = HashSet::default();
    loop {
        let (own, same) = alike_reads(code, &ballots, &wave);
        let u = crate::uniform::analyze_with(code, &same, &wave.union(&leave).copied().collect());
        let own: BTreeSet<u32> = own.union(&spilled).copied().collect();
        let meets = |i: &Inst| ballots.contains(&i.pc) || i.base_name() == Some("s_barrier") || crate::cross_lane(i) && !own.contains(&i.pc);
        let any = |i: &Inst| u.divergent_branches.contains(&i.pc) && !i.name().unwrap_or("").contains("exec");
        // (Where the lanes meet or a branch asks for any of them: there all must run.)
        let part = code.iter().find_map(|i| {
            let at = u.is_uniform(i.pc);
            if !at && (meets(i) || !own_any && any(i)) {
                return Some((i, u.parted_at(i.pc)));
            }
            (at && !own_any && any(i)).then_some((i, Some(i.pc)))
        });
        let Some((bad, by)) = part else {
            let asks: crate::HashMap<u32, (u16, bool)> = (0..code.len()).filter(|&k| u.divergent_branches.contains(&code[k].pc) || wave.contains(&code[k].pc)).filter_map(|k| Some((code[k].pc, ask(k)?))).collect();
            if let Some(why) = number_as_mask(code, &ballots, &asks).or_else(|| scalars_escape(code, &u)) {
                return Err(why);
            }
            let mut any: Vec<u32> = code.iter().filter(|i| any(i)).map(|i| i.pc).collect();
            any.sort_unstable();
            return Ok(Plan { ballots, own_reads: own, uniformity: u, any, wave, leave, asks });
        };
        // The branch the lanes part at, decided for the wave.
        let no = || format!("{:#x}: {} where the lanes may have parted ({:#x})", bad.pc, bad.name().unwrap_or("?"), by.unwrap_or(0));
        let by = by.ok_or_else(no)?;
        if joins.is_some_and(|j| leaves_alone(code, &cfg, index(by), &ballots, &own, j)) && leave.insert(by) {
            continue;
        }
        if ask(index(by)).is_none() || wave.len() >= 64 || !wave.insert(by) {
            return Err(no());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tables::*;

    /// Lane 0 alone, written as a constant: sliced where the translator can, else no plan (cs bb4bbad1's append).
    #[test]
    fn numbers_as_masks() {
        let op = |t: Table, n: &str| t.iter().find(|(_, x)| x.split('/').next() == Some(n)).unwrap().0 as u32;
        let sop1 = |n: &str, d: u32, s: u32| (0x17D << 23) | (d << 16) | (op(SOP1, n) << 8) | s;
        let end = 0xBF81_0000u32;
        let not = crate::decode_program(&[sop1("s_not_b64", 106, 194), sop1("s_mov_b64", 126, 106), end]).unwrap();
        assert_eq!(crate::translate::native::mask_constants(&not, true).get(&0), Some(&[Some((1, 0)), None]));
        assert_eq!(number_as_mask(&not, &HashSet::default(), &Default::default()), None);
        let moved = crate::decode_program(&[sop1("s_mov_b64", 4, 129), sop1("s_mov_b64", 126, 4), end]).unwrap();
        assert!(number_as_mask(&moved, &HashSet::default(), &Default::default()).is_some());
        let all = crate::decode_program(&[sop1("s_mov_b64", 4, 193), sop1("s_mov_b64", 126, 4), end]).unwrap();
        assert_eq!(number_as_mask(&all, &HashSet::default(), &Default::default()), None);
    }

    /// A lane with nothing to do leaves a region alone where the others read only each other, and stays where EXEC
    /// is widened before they meet, where a neighbour's value is read though EXEC masks it off, and past a barrier.
    #[test]
    fn leaving_alone() {
        // v_cmp_lt_f32 vcc, 0, v1 ; s_and_saveexec_b64 s[8:9], vcc ; s_cbranch_execz past ; <mid> ;
        // v_sub_f32 v2, dpp(v1), v1 ; past: s_mov_b64 exec, s[8:9] ; s_endpgm
        let run = |mid: &[u32], dpp: u32| {
            let mut w = vec![0x7C02_0280, 0xBE88_246A, 0xBF88_0000 | (mid.len() as u32 + 2)];
            w.extend(mid);
            w.extend([0x0804_02FA, dpp, 0xBEFE_0408, 0xBF81_0000]);
            let code = crate::decode_program(&w).unwrap();
            let p = plan(&code, true, Some(&HashSet::default())).unwrap();
            (p.wave.contains(&8), p.leave.contains(&8))
        };
        let quad = 0xFF00_B101; // quad_perm of v1
        assert_eq!(run(&[], quad), (false, true));
        assert_eq!(run(&[0xBE8A_047E, 0xBEFE_040A], quad), (false, true)); // EXEC saved in there and put back
        assert_eq!(run(&[0xBEFE_0408], quad), (true, false)); // s_mov_b64 exec, s[8:9]
        assert_eq!(run(&[], quad | 1 << 18), (true, false)); // fetch-inactive
        assert_eq!(run(&[0xBF8A_0000], quad), (true, false)); // s_barrier
        let code = crate::decode_program(&[0x7C02_0280, 0xBE88_246A, 0xBF88_0002, 0x0804_02FA, quad, 0xBEFE_0408, 0xBF81_0000]).unwrap();
        assert!(plan(&code, true, None).unwrap().leave.is_empty());
    }

    /// What a reduction leaves in a register is read by a lane that has not written it again, and by no other.
    #[test]
    fn stale_reads() {
        let sop2 = |n: &str, d: u32, a: u32, b: u32| {
            let op = SOP2.iter().find(|(_, x)| x.split('/').next() == Some(n)).unwrap().0 as u32;
            2 << 30 | op << 23 | d << 16 | b << 8 | a
        };
        // v_mov_b32 v1, v2 ; v_mov_b32 v3, v1 ; s_and_saveexec_b64 s[8:9], vcc ; s_mov_b64 exec, s[8:9]
        let (set, get, narrow, back) = (0x7E02_0302, 0x7E06_0301, 0xBE88_246A, 0xBEFE_0408);
        let (all, other) = (0xBEFE_04C1, sop2("s_andn2_b64", 126, 8, 126)); // s_mov_b64 exec, -1 ; the lanes of s[8:9] left out
        let run = |words: &[u32]| {
            let mut w = vec![all, set];
            w.extend(words);
            w.push(0xBF81_0000);
            stale_read(&crate::decode_program(&w).unwrap(), 4, 1, &[]).map(|pc| pc / 4 - 2)
        };
        assert_eq!(run(&[get]), Some(0));
        assert_eq!(run(&[set, get]), None);
        assert_eq!(run(&[narrow, set, get]), None);
        assert_eq!(run(&[narrow, set, get, back, get]), Some(4)); // the lanes left out read what was there
        assert_eq!(run(&[narrow, set, other, get]), Some(3));
        assert_eq!(run(&[narrow, set, other, set, back, get]), None); // both halves wrote
        assert_eq!(run(&[narrow, set, 0x0804_02FA, 0xFF00_B101]), None); // v_sub_f32 v2, dpp(v1), v1: neighbours that are on
        assert_eq!(run(&[narrow, set, 0x0804_02FA, 0xFF04_B101]), Some(2)); // the same with fetch-inactive: any neighbour
        assert_eq!(run(&[narrow, 0xBF88_0001, set, get]), None); // s_cbranch_execz past the write: no lane is on
        assert_eq!(run(&[narrow, 0xBF86_0001, set, get]), Some(3)); // s_cbranch_vccz: lanes may be
    }
}
