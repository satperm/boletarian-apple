//! Instances nobody sees left out of the title's instanced draws (macOS; `DS_NATIVE_INST_CULL=0`: off).
//!
//! The title draws some objects as thousands of instances of one small mesh, a list of instance numbers and
//! one indirect record: the Leechmonger is 36,000 leeches of 116 triangles, drawn whole in the depth pass and
//! whole again in the G-buffer (10.8 million vertices each), most of them behind other leeches. The second
//! time the depth is there already: a kernel (vkmtl's cull.m) looks each instance's box up in it and writes a
//! list and a record of those that can still pass the depth test; the draw takes these in place of the title's.
//! Standing before the Leechmonger the frame is 5 % shorter (all such draws left out: 7.7 %); `DS_NATIVE_AB=icull`
//! has both ways in one run.
//!
//! In the depth pass itself (`DS_NATIVE_INST_CULL=1`: not there) the draw goes in two: first the instances seen in the last
//! frame, then, behind the pass's other draws, those of the rest that the depth so far does not hide. Whatever the
//! last frame said, each instance is drawn or looked up. Another 6 % of that frame (`DS_NATIVE_AB=icull2`).
//!
//! Told by the vertex program's code hash, whose layout is written down here: user words 0-1 point at four
//! pointers (vertex buffers, the view's constants, the instances' table, the material's constants), word 2 is
//! the first place in the list.

use super::shadow::Prog;
use ::native::exec::{CullJob, DrawArgs, DynState, Exec, Targets};
use ::native::record::Writer;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};

/// The G-buffer vertex programs that read their instances so.
const PROGS: [u64; 1] = [0x3d0d_16b4_3ade_5d94];
/// The most instances of one draw taken (its list's room in the ring: 4 bytes each).
const MOST: u32 = 262_144;
/// Fewer instances than this are drawn as they are: their kernel costs what it saves.
const FEW: u32 = 1024;

/// The depth pass's, with the same layout.
const FIRST: [u64; 1] = [0x16af_6c88_cc3a_b74f];

fn mode() -> u8 {
    static M: OnceLock<u8> = OnceLock::new();
    *M.get_or_init(|| std::env::var("DS_NATIVE_INST_CULL").ok().and_then(|v| v.parse().ok()).unwrap_or(2))
}

/// `DS_NATIVE_INST_CULL_VIEW=0`: the view's constants read as the draw is recorded, as before 2026-12-31.
fn view_by_gpu() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var("DS_NATIVE_INST_CULL_VIEW").ok().as_deref() != Some("0"))
}

/// Which of a program's draws are looked at: those after the depth pass, or the depth pass's own.
#[derive(Clone, Copy, PartialEq, Debug)]
pub(super) enum Pass {
    After,
    Depth,
}

pub(super) fn takes(vs: u64) -> Option<Pass> {
    let p = if PROGS.contains(&vs) && mode() > 0 {
        Pass::After
    } else if FIRST.contains(&vs) && mode() > 1 && ::native::gpu::phase_of("icull2") != Some(false) {
        Pass::Depth
    } else {
        return None;
    };
    (::native::gpu::phase_of("icull") != Some(false)).then_some(p)
}

fn words<const N: usize>(a: u64) -> Option<[u32; N]> {
    if a & 3 != 0 || !crate::gpu::cp::guest_readable(a, 4 * N as u64) {
        return None;
    }
    // SAFETY: readable, dwords.
    Some(std::array::from_fn(|k| unsafe { ((a + 4 * k as u64) as *const u32).read_volatile() }))
}

struct Buf {
    base: u64,
    stride: u32,
    records: u32,
    format: u32,
    swizzle: u32,
}

fn buf(v: [u32; 4]) -> Buf {
    Buf { base: v[0] as u64 | ((v[1] & 0xffff) as u64) << 32, stride: v[1] >> 16 & 0x3fff, records: v[2], format: v[3] >> 12 & 0x7f, swizzle: v[3] & 0x1ff }
}

fn half(h: u16) -> f32 {
    let (s, e, m) = ((h >> 15) as i32, (h >> 10 & 31) as i32, (h & 1023) as f32);
    let v = if e == 0 { m * 2f32.powi(-24) } else { (1.0 + m / 1024.0) * 2f32.powi(e - 15) };
    if s != 0 { -v } else { v }
}

/// The box of a mesh's positions, from its vertex buffer.
fn bounds(b: &Buf) -> Option<([f32; 3], [f32; 3])> {
    let size = match b.format {
        74 => 12,
        77 => 16,
        65 | 66 | 71 => 8,
        _ => return None,
    };
    if b.records == 0 || b.records > 8192 || b.stride < size || b.swizzle != 0x1ac {
        return None;
    }
    let n = b.records as u64 * b.stride as u64;
    if !crate::gpu::cp::guest_readable(b.base, n) {
        return None;
    }
    let (mut lo, mut hi) = ([f32::MAX; 3], [f32::MIN; 3]);
    for i in 0..b.records as u64 {
        for k in 0..3u64 {
            let a = b.base + i * b.stride as u64;
            // SAFETY: inside the readable range.
            let x = unsafe {
                match size {
                    8 => {
                        let h = ((a + 2 * k) as *const u16).read_unaligned();
                        match b.format {
                            65 => h as f32 / 65535.0,
                            66 => (h as i16 as f32 / 32767.0).max(-1.0),
                            _ => half(h),
                        }
                    }
                    _ => ((a + 4 * k) as *const f32).read_unaligned(),
                }
            };
            if !x.is_finite() {
                return None;
            }
            lo[k as usize] = lo[k as usize].min(x);
            hi[k as usize] = hi[k as usize].max(x);
        }
    }
    Some((lo, hi))
}

/// Why a draw of such a program was left whole: said once each.
fn whole<T>(why: usize, what: impl FnOnce() -> String) -> Option<T> {
    static SAID: AtomicU64 = AtomicU64::new(0);
    if SAID.fetch_or(1 << why, Relaxed) & (1 << why) == 0 {
        crate::info!("native cull: a draw left whole: {}", what());
    }
    None
}

/// The next draw's unseen instances left out: its job made (`Exec::cull_next`), its record `vrec` turned to the
/// list the kernel writes. Nothing changed where anything is not as written down above.
///
/// The depth pass's: the record and the job of its second draw (`Exec::draw_late`).
pub(super) fn arm(ex: &mut Exec, pass: Pass, prog: &Prog, w: &Writer, vrec: &mut [u32], args: DrawArgs, t: &Targets, s: &DynState) -> Option<(Vec<u32>, CullJob)> {
    let DrawArgs::Indirect { args, max: 1, stride: 20, count: None, index: Some(_) } = args else {
        return whole(0, || format!("its arguments {args:?}"));
    };
    use ash::vk::CompareOp as C;
    let depth = t.depth.is_some() && t.ds_clear.is_none() && s.z_test;
    let fits = match pass {
        Pass::After => !s.z_write && matches!(s.z_op, C::EQUAL | C::GREATER_OR_EQUAL),
        Pass::Depth => s.nearest_wins() && t.colors.iter().all(|c| c.is_none()),
    };
    if !depth || !fits {
        return whole(if pass == Pass::Depth { 5 } else { 1 }, || format!("{pass:?}: depth {}, clear {}, test {}, write {}, stencil {} {:?}, {:?}", t.depth.is_some(), t.ds_clear.is_some(), s.z_test, s.z_write, s.s_test, s.stencil, s.z_op));
    }
    let first = vrec[2];
    let t: [u32; 8] = words(vrec[0] as u64 | (vrec[1] as u64) << 32)?;
    let at = |k: usize| t[k] as u64 | (t[k + 1] as u64) << 32;
    let pos = buf(words(at(0) + 0x10)?);
    let rows: [u32; 16] = words(at(2) + 0xc0)?;
    let jit: [u32; 2] = words(at(2) + 0x1c0)?;
    let inst = buf(words(at(4) + 0x40)?);
    let list = buf(words(at(4) + 0x50)?);
    let mat: [u32; 4] = words(at(6) + 0x10)?;
    let cap = list.records.saturating_sub(first).min(MOST);
    // How many instances it has had lately: the record as it stands in guest memory (this frame's, or the last
    // that had its place), the most of the last looks, forgotten slowly. Few: the draw stays whole.
    let many = {
        static LATELY: parking_lot::Mutex<Vec<(u64, u32)>> = parking_lot::const_mutex(Vec::new());
        let now = words::<2>(args + 4).map_or(0, |x| x[0]).min(cap);
        let mut g = LATELY.lock();
        if g.len() > 256 {
            g.clear();
        }
        match g.iter_mut().find(|x| x.0 == pos.base) {
            Some(x) => {
                x.1 = now.max(x.1 - x.1 / 32);
                x.1
            }
            None => {
                g.push((pos.base, now));
                now
            }
        }
    };
    if many < FEW {
        return None;
    }
    if list.stride != 4 || inst.stride < 112 || list.records.saturating_sub(first) > MOST || cap == 0 || !ex.mirror.contains(list.base, 4 * list.records as u64) || !ex.mirror.contains(inst.base, inst.stride as u64) || !ex.mirror.contains(args, 20) {
        return whole(2, || format!("its lists: {} of {} bytes from {first}, instances of {} bytes", list.records, list.stride, inst.stride));
    }
    let Some((lo, hi)) = bounds(&pos) else {
        return whole(3, || format!("its positions: format {}, {} of {} bytes, swizzle {:#x}", pos.format, pos.records, pos.stride, pos.swizzle));
    };
    let device = |a: u64| ex.mirror.address + (a - ex.mirror.base);
    // (The view's constants, read by the kernels themselves: the title's own compute copies each view's to the
    // same place in turn, the spot lights' among them, so what stands there now, as this is recorded, may be a
    // light's: every leech outside its picture and left out for a frame, one frame in fourteen before the
    // Leechmonger until 2026-12-31. `rows` and `jit` where they are not in the mirror.)
    let view = if view_by_gpu() && ex.mirror.contains(at(2), 0x1c8) { device(at(2)) } else { 0 };
    let (d_inst, d_list, d_args) = (device(inst.base), device(list.base), device(args));
    // The list's address entry in the record, by its address (128-aligned, what is left over in the range)
    // and its bytes.
    let over = d_list & 127;
    let Some(e) = (0..prog.plan.resources.len()).map(|r| w.address_entry(r)).find(|&e| {
        vrec.get(e..e + 3).is_some_and(|x| {
            let a = x[0] as u64 | (x[1] as u64) << 32;
            (a == d_list && x[2] == 4 * list.records) || (a == d_list - over && x[2] as u64 == 4 * list.records as u64 + over)
        })
    }) else {
        return whole(4, || format!("no entry of its record is the list's {d_list:#x}: {:x?}; its V# {:x?}", (0..prog.plan.resources.len()).map(|r| vrec.get(w.address_entry(r)..w.address_entry(r) + 4).map(<[u32]>::to_vec)).collect::<Vec<_>>(), words::<4>(at(4) + 0x50)));
    };
    // (The list's address entry for a list the kernel wrote.)
    let entry = vrec[e] as u64 | (vrec[e + 1] as u64) << 32;
    let turn = |v: &mut [u32], out: u64| {
        let to = out.wrapping_sub(4 * first as u64).wrapping_sub(d_list - entry);
        v[e] = to as u32;
        v[e + 1] = (to >> 32) as u32;
    };
    let v = &s.viewport;
    let fl = |x: [f32; 3]| [x[0].to_bits(), x[1].to_bits(), x[2].to_bits(), 0];
    let vp = [v.x, v.y, v.width, v.height, v.min_depth, v.max_depth].map(f32::to_bits);
    let threads = many.next_multiple_of(64);
    // (`marks`: the bytes of who was seen in the last frame, who is now, and who went in the first draw.)
    let job = |flags: u32, out: u64, rec: u64, marks: [u64; 3]| {
        let mut j: Vec<u8> = Vec::with_capacity(232);
        for a in [d_inst, d_list, out, d_args, rec] {
            j.extend(a.to_le_bytes());
        }
        for x in [inst.stride, first, threads, flags].iter().chain(&rows).chain(&jit).chain(&mat[2..4]).chain(&fl(lo)).chain(&fl(hi)).chain(&vp) {
            j.extend(x.to_le_bytes());
        }
        for a in marks {
            j.extend(a.to_le_bytes());
        }
        for x in [cap, inst.records] {
            j.extend(x.to_le_bytes());
        }
        j.extend(view.to_le_bytes());
        j
    };
    if pass == Pass::After {
        let (out, rec) = ex.cull_room(cap)?;
        let j = job(0, out, ex.ring_address(rec), [0; 3]);
        ex.cull_next(&j, rec, threads).ok()?;
        turn(vrec, out);
        note(ex, rec, &j);
        return None;
    }
    if inst.records > MOST {
        return whole(6, || format!("{} instances in its table", inst.records));
    }
    let (now, mark) = (ex.cull_bytes(inst.records as u64)?, ex.cull_bytes(cap as u64)?);
    // (Where the last frame's kernel wrote: in the ring, so long overwritten if the mesh was not drawn for a while.
    // Any bytes will do, they only part the instances between the two draws.)
    let before = {
        static LAST: parking_lot::Mutex<Vec<(u64, u32, u64)>> = parking_lot::const_mutex(Vec::new());
        let mut g = LAST.lock();
        if g.len() > 64 {
            g.clear();
        }
        match g.iter_mut().find(|x| (x.0, x.1) == (pos.base, inst.records)) {
            Some(x) => std::mem::replace(&mut x.2, now),
            None => {
                g.push((pos.base, inst.records, now));
                0
            }
        }
    };
    let (out, rec) = ex.cull_room(cap)?;
    let (out2, rec2) = ex.cull_room(cap)?;
    let j = job(2, out2, ex.ring_address(rec2), [before, now, mark]);
    ex.cull_next(&j, rec2, threads).ok()?;
    let late = ex.draw_cull.take()?;
    let j = job(1, out, ex.ring_address(rec), [before, now, mark]);
    ex.cull_next(&j, rec, threads).ok()?;
    let mut v = vrec.to_vec();
    turn(&mut v, out2);
    turn(vrec, out);
    Some((v, late))
}

/// The instances drawn of those asked for, now and then (the records of 8 draws ago).
fn note(ex: &Exec, rec: u64, job: &[u8]) {
    static LAST: parking_lot::Mutex<(std::collections::VecDeque<u64>, u64, u64, u64)> = parking_lot::const_mutex((std::collections::VecDeque::new(), 0, 0, 0));
    let mut g = LAST.lock();
    if g.3 == 0 {
        let f: Vec<f32> = job[56..].chunks_exact(4).map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect();
        crate::info!("native cull: the first draw: rows {:?}, jitter {:?}, wind {:?}, box {:?}, viewport {:?}", &f[..16], &f[16..18], &f[18..20], &f[20..28], &f[28..34]);
    }
    g.3 += 1;
    g.0.push_back(rec);
    if g.0.len() > 8 {
        let at = g.0.pop_front().unwrap();
        let w: [u32; 6] = ex.ring_words(at);
        g.1 += w[1] as u64;
        g.2 += w[5] as u64;
    }
    if g.3 % 16384 == 0 {
        crate::info!("native cull: {} draws so far; {} of {} instances drawn in the last 16384 ({:.0} %)", g.3, g.1, g.2, 100.0 * g.1 as f64 / g.2.max(1) as f64);
        (g.1, g.2) = (0, 0);
    }
}
