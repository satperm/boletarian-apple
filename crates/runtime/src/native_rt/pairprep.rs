//! Whole graphics pipelines made ahead for macOS (`libprep`'s last part).
//!
//! Metal links a draw's two stages in the pipeline: with every stage's library prepared, a pair
//! met for the first time still waited for its pipeline (~66 ms) and, where the pixel stage reads
//! what the vertex stage does not write, for a vertex library of the pair's own (~126 ms). Here
//! the pairs come from the game's files and their states from play:
//!
//! - **The pairs.** A material (`.cmat`) names its shader bundle and its techniques: each a pass
//!   and a kind, a vertex and a pixel program (0x11) or one compute program (0x20), which take the
//!   bundle's programs in order. 9,030 distinct pairs in the whole game; 96% of the graphics
//!   variants play had kept were among them (2026-12-23).
//! - **The states.** A pass draws in one to six states (targets, blending, the pixel stage's
//!   outputs, the instance's base), learned from the variants play kept whose pair is known, and
//!   saved beside the shaders (`pass-states.txt`) so another home without play has them. Of the
//!   kept variants 99.9% had a state another pair of their pass had shown. A new player has no
//!   play to learn from: `STATES` has the 41 states of the 11 passes known so far (without it, a
//!   first benchmark on a new Mac made ~3,700 pipelines while it ran, 73 of its frames waiting
//!   for them, 2026-12-26).
//!
//! Made in the general forms (`exec::general_of`), those a first draw waits for; the variants for
//! the meshes' vertex formats are made behind them in play, as before.

use super::draws::PsState;
use super::prep::Variant;
use super::shadow::Prog;
use native::exec::GfxDesc;
use native::shaderlib::{Bundle, Kind, Object};
use rdna::translate::NumClass;
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::Instant;

/// The passes' states known ahead, in `pass-states.txt`'s form: targets, blending and outputs only.
const STATES: &str = include_str!("pass-states.txt");

/// A stage of the game's files: its bundle and place in it.
type At = (usize, usize);

/// The materials' techniques by shader bundle (its path in the game's files, lower case): the pass
/// and the kind of each, in the bundle's order. `list` and `read` as `shaderlib::read_game_with`'s.
pub(super) fn read_techniques(list: &dyn Fn(&str) -> Vec<(String, bool)>, read: &dyn Fn(&str) -> Result<Vec<u8>, String>) -> HashMap<String, Vec<(u32, u32)>> {
    let mut out = HashMap::new();
    let mut dirs = vec![String::new()];
    while let Some(d) = dirs.pop() {
        for (name, is_dir) in list(&d) {
            let p = if d.is_empty() { name } else { format!("{d}/{name}") };
            if is_dir {
                dirs.push(p);
            } else if p.to_ascii_lowercase().ends_with(".cmat")
                && let Some((k, t)) = read(&p).ok().and_then(|b| material(&b))
            {
                out.insert(k, t);
            }
        }
    }
    out
}

/// A material's bundle and techniques: at 0x20 the bundle's path (its length in LEB128, `$/` for
/// the game's root, `****` for the platform's folder), the techniques' count, then each one's pass
/// and kind.
fn material(b: &[u8]) -> Option<(String, Vec<(u32, u32)>)> {
    let (mut p, mut n, mut shift) = (0x20usize, 0usize, 0u32);
    loop {
        let c = *b.get(p)?;
        p += 1;
        n |= usize::from(c & 0x7F) << shift;
        shift += 7;
        if c & 0x80 == 0 {
            break;
        }
        if shift > 28 {
            return None;
        }
    }
    let path = std::str::from_utf8(b.get(p..p.checked_add(n)?)?).ok()?.strip_prefix("$/")?.replace("****", "_ps5").to_ascii_lowercase();
    p += n;
    let word = |at: usize| Some(u32::from_le_bytes(b.get(at..at + 4)?.try_into().ok()?));
    let count = word(p)? as usize;
    if count > 64 {
        return None;
    }
    let t = (0..count).map(|i| Some((word(p + 4 + 8 * i)?, word(p + 8 + 8 * i)?))).collect::<Option<Vec<_>>>()?;
    Some((path, t))
}

/// The state a pass draws in, without the pair's own (`PsState::inputs` and `input_addr`).
#[derive(Clone, PartialEq, Eq, Hash)]
struct State {
    desc: GfxDesc,
    mrt: [(u8, u8); 8],
    early: bool,
    early_ok: bool,
    ps_wave64: bool,
    vs_wave64: bool,
    base: Option<u16>,
}

impl State {
    fn of(v: &Variant) -> Option<State> {
        let Variant::Gfx { desc, ps_state: p, vs_wave64, base_instance, batched: false, .. } = v else { return None };
        Some(State { desc: *desc, mrt: p.mrt, early: p.early, early_ok: p.early_ok, ps_wave64: p.wave64, vs_wave64: *vs_wave64, base: *base_instance })
    }

    /// As a kept variant's line without programs (`pass-states.txt`).
    fn variant(&self) -> Variant {
        let ps_state = PsState { inputs: Vec::new(), input_addr: 0, mrt: self.mrt, early: self.early, early_ok: self.early_ok, kill: false, wave64: self.ps_wave64 };
        Variant::Gfx { vs: 0, ps: None, vclasses: Vec::new(), pclasses: Vec::new(), desc: self.desc, ps_state, vs_wave64: self.vs_wave64, base_instance: self.base, batched: false }
    }

    fn fits(&self, p: &PsState) -> bool {
        self.mrt == p.mrt && self.early == p.early && self.early_ok == p.early_ok && self.ps_wave64 == p.wave64
    }
}

pub(super) struct Stage {
    pub(super) kind: Kind,
    pub(super) words: Vec<u32>,
    pub(super) user_sgprs: u16,
    pub(super) exe: bool,
    pub(super) id: u64,
    object: Vec<u8>,
}

/// The general forms a first draw may wait for: float images, and the dynamic form where the
/// program has images it never samples.
fn forms_of(p: &Prog) -> &'static [&'static [(usize, NumClass)]] {
    const DYN: &[(usize, NumClass)] = &[(super::exec::DYN_FORM, NumClass::Uint)];
    if p.dyn_images != 0 { &[&[], DYN] } else { &[&[]] }
}

/// The pipelines of the materials' pairs in their passes' states made into vkmtl's store.
/// `ident`: a stage's identity; `ps_forms`: a pixel stage's states with a vertex stage's
/// parameters; `run`: `libprep::on_workers`.
#[allow(clippy::too_many_arguments)]
pub(super) fn prepare(
    f: &native::exec::PipeFactory,
    store: &native::store::Store,
    base: native::store::Key,
    part: bool,
    bundles: &[Bundle],
    techniques: &HashMap<String, Vec<(u32, u32)>>,
    run: &dyn Fn(usize, &(dyn Fn(usize) -> usize + Sync), &(dyn Fn(usize, f64) -> String + Sync), &(dyn Fn(usize) + Sync)),
) {
    let t0 = Instant::now();
    // The pairs, by the stages' identities (one bundle's stage stands for all alike).
    let mut stages: HashMap<At, Stage> = HashMap::new();
    let mut pairs: HashMap<(u64, u64), (At, At, HashSet<u32>)> = HashMap::new();
    let mut unlike = 0usize;
    for (bi, b) in bundles.iter().enumerate() {
        let Some(t) = techniques.get(&b.path.to_ascii_lowercase()) else { continue };
        if t.iter().map(|x| if x.1 == 0x11 { 2 } else { 1 }).sum::<usize>() != b.programs.len() {
            unlike += 1;
            continue;
        }
        let mut at = 0;
        for &(pass, kind) in t {
            if kind != 0x11 {
                at += 1;
                continue;
            }
            let (v, p) = ((bi, at), (bi, at + 1));
            at += 2;
            for s in [v, p] {
                if let std::collections::hash_map::Entry::Vacant(e) = stages.entry(s)
                    && let Some(x) = stage(b, s.1)
                {
                    e.insert(x);
                }
            }
            let (Some(vs), Some(ps)) = (stages.get(&v), stages.get(&p)) else { continue };
            if vs.kind == Kind::Ngg && ps.kind == Kind::Pixel {
                pairs.entry((vs.id, ps.id)).or_insert_with(|| (v, p, HashSet::new())).2.insert(pass);
            }
        }
    }
    // The passes' states: play's, and those saved before.
    let mut states: HashMap<u32, HashSet<State>> = HashMap::new();
    let mut known = 0usize;
    let kept = super::prep::variants();
    for v in &kept {
        let Variant::Gfx { vs, ps: Some(ps), .. } = v else { continue };
        let (Some((_, _, passes)), Some(s)) = (pairs.get(&(*vs, *ps)), State::of(v)) else { continue };
        known += 1;
        // (A pair of several passes says nothing of which one it was drawn in.)
        if let (1, Some(p)) = (passes.len(), passes.iter().next()) {
            states.entry(*p).or_default().insert(s);
        }
    }
    let file = super::native_cache().join("pass-states.txt");
    let told = std::fs::read_to_string(&file).unwrap_or_default();
    for l in told.lines().chain(STATES.lines()) {
        if let Some((p, v)) = l.split_once(' ')
            && let (Ok(p), Some(s)) = (p.parse::<u32>(), super::prep::decode(v).as_ref().and_then(State::of))
        {
            states.entry(p).or_default().insert(s);
        }
    }
    let mut lines: Vec<String> = states.iter().flat_map(|(p, s)| s.iter().map(move |s| format!("{p} {}\n", super::prep::encode(&s.variant())))).collect();
    lines.sort_unstable();
    let text: String = lines.concat();
    if text != told
        && let Err(e) = std::fs::write(&file, &text)
    {
        crate::warn!("native prepare: {}: {e}", file.display());
    }
    // The jobs: a pair, each of its passes' states with the pixel stage's form in it.
    let mut jobs: Vec<(At, At, Vec<(State, PsState)>)> = Vec::new();
    let mut formless = 0usize;
    for (v, p, passes) in pairs.values() {
        let (Some(vs), Some(ps)) = (stages.get(v), stages.get(p)) else { continue };
        let (Some(vo), Some(po)) = (Object::parse(&vs.object), Object::parse(&ps.object)) else { continue };
        let params: HashMap<u8, u8> = vo.output_semantic_words().iter().map(|w| ((w & 0xFF) as u8, ((w >> 8) & 0x1F) as u8)).collect();
        let forms = super::libprep::ps_forms(&po, &params, false);
        let want: HashSet<&State> = passes.iter().filter_map(|p| states.get(p)).flatten().collect();
        let todo: Vec<(State, PsState)> = want.iter().filter_map(|s| forms.iter().find(|f| s.fits(f)).map(|f| ((*s).clone(), f.clone()))).collect();
        if todo.is_empty() {
            formless += 1;
        } else {
            jobs.push((*v, *p, todo));
        }
    }
    let size = |j: usize| stages.get(&jobs[j].0).map_or(0, |s| s.words.len()) + stages.get(&jobs[j].1).map_or(0, |s| s.words.len());
    let mut order: Vec<usize> = (0..jobs.len()).collect();
    order.sort_by_key(|&j| std::cmp::Reverse(size(j)));
    let of = |i: usize| &jobs[order[i]];
    crate::info!(
        "native prepare: pairs: {} materials' bundles, {} pairs of stages ({unlike} bundles unlike their techniques), {} states in {} passes ({known} of {} kept variants are such pairs); {} pairs with a state, {formless} without, {} pipelines; read in {:.1} s",
        techniques.len(),
        pairs.len(),
        states.values().map(HashSet::len).sum::<usize>(),
        states.len(),
        kept.len(),
        jobs.len(),
        jobs.iter().map(|j| j.2.len()).sum::<usize>(),
        t0.elapsed().as_secs_f64()
    );
    let vprogs: HashMap<u64, OnceLock<Option<Prog>>> = jobs.iter().filter_map(|j| stages.get(&j.0)).map(|s| (s.id, OnceLock::new())).collect();
    let (built, skipped, failed) = (AtomicU64::new(0), AtomicU64::new(0), AtomicU64::new(0));
    let fails: Mutex<Vec<String>> = Mutex::new(Vec::new());
    let fail = |e: String| {
        failed.fetch_add(1, Ordering::Relaxed);
        let mut l = fails.lock().unwrap_or_else(|e| e.into_inner());
        if l.len() < 12 {
            l.push(e);
        }
    };
    let line = |begun: usize, secs: f64| format!("{begun} of {} pairs begun in {secs:.0} s: {} pipelines made or found, {} failed, {} pairs noted done before", jobs.len(), built.load(Ordering::Relaxed), failed.load(Ordering::Relaxed), skipped.load(Ordering::Relaxed));
    run(jobs.len(), &|i| size(order[i]), &line, &|i| {
        let (v, p, todo) = of(i);
        let (Some(vs), Some(ps)) = (stages.get(v), stages.get(p)) else { return };
        let mut k = base;
        k.bytes(b"pair1");
        k.u64(vs.id);
        k.u64(ps.id);
        let mut names: Vec<String> = todo.iter().map(|(s, _)| super::prep::encode(&s.variant())).collect();
        names.sort_unstable();
        names.iter().for_each(|n| k.bytes(n.as_bytes()));
        let k = k.get();
        if store.get('p', k).is_some() {
            skipped.fetch_add(1, Ordering::Relaxed);
            return;
        }
        let Some(vp) = vprogs.get(&vs.id).and_then(|c| c.get_or_init(|| super::shadow::make_prog(2, vs.user_sgprs, &vs.words, Some(vs.exe)).ok().map(|x| x.0)).as_ref()) else {
            return fail(format!("vertex program {:016x} not read", vs.id));
        };
        let pp = match super::shadow::make_prog(1, ps.user_sgprs, &ps.words, Some(ps.exe)) {
            Ok(x) => x.0,
            Err(e) => return fail(format!("pixel program {:016x}: {e}", ps.id)),
        };
        let mut all = true;
        for (s, form) in todo {
            let (vi, pi) = (vp.insts.get(), pp.insts.get());
            for vc in forms_of(vp) {
                for pc in forms_of(&pp) {
                    let (a, b) = super::exec::gfx_specs_of(vp, Some(&pp), vc, pc, form, s.vs_wave64, s.base, false, part);
                    let r = b.as_ref().ok_or_else(|| "no pixel spec".to_string()).and_then(|b| native::exec::build_gfx(f, vp.hash, pp.hash, (&vi, &vp.plan, &a), Some((&pi, &pp.plan, b)), &s.desc));
                    match r {
                        Ok(x) => {
                            x.destroy(f.device());
                            built.fetch_add(1, Ordering::Relaxed);
                        }
                        Err(e) => {
                            all = false;
                            fail(format!("{:016x} with {:016x}: {e}", vs.id, ps.id));
                        }
                    }
                }
            }
        }
        if all {
            store.put('p', k, &[1]);
        }
    });
    store.flush();
    crate::info!("native prepare: pairs: {}", line(jobs.len(), t0.elapsed().as_secs_f64()));
    for e in fails.lock().unwrap_or_else(|e| e.into_inner()).iter() {
        crate::warn!("native prepare: failed: {e}");
    }
}

/// Program `i` of bundle `b` as a graphics stage.
pub(super) fn stage(b: &Bundle, i: usize) -> Option<Stage> {
    let p = b.programs.get(i)?;
    let o = Object::parse(&p.object)?;
    let kind = o.kind();
    let k = match kind {
        Kind::Pixel => 1u8,
        Kind::Ngg => 2,
        _ => return None,
    };
    let words = p.code.get(o.program_offset().unwrap_or(0) as usize / 4..).filter(|w| !w.is_empty())?.to_vec();
    let user_sgprs = o.user_sgprs();
    let id = super::libprep::ident(k, user_sgprs, &words)?;
    Some(Stage { kind, words, user_sgprs, exe: b.origin == native::shaderlib::Origin::Executable, id, object: p.object.clone() })
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_known_states_read() {
        for l in super::STATES.lines() {
            let (p, v) = l.split_once(' ').expect("a pass and its state");
            assert!(p.parse::<u32>().is_ok(), "{l}");
            assert!(crate::native_rt::prep::decode(v).as_ref().and_then(super::State::of).is_some(), "{l}");
        }
        assert_eq!(super::STATES.lines().count(), 41);
    }

    #[test]
    fn a_material_names_its_bundle_and_techniques() {
        let path = b"$/materials/x/****/bundledshaders_1.csdr";
        let mut b = vec![0u8; 0x20];
        b.push(path.len() as u8);
        b.extend_from_slice(path);
        for w in [2u32, 9, 0x11, 3, 0x20] {
            b.extend_from_slice(&w.to_le_bytes());
        }
        let (k, t) = super::material(&b).expect("reads");
        assert_eq!(k, "materials/x/_ps5/bundledshaders_1.csdr");
        assert_eq!(t, vec![(9, 0x11), (3, 0x20)]);
        assert!(super::material(&b[..b.len() - 1]).is_none());
    }
}
