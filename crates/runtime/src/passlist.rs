//! Diagnosis (`DS_LISTS_CHECK=1`): the title's per-pass lists of the objects it draws itself (not
//! by its GPU-driven batches) as `eboot+0xab57d0` finds them: rsi the view's lists (a vector of
//! 0x20-byte items a pass at +0x178 + 40 * pass), rdx the render context, ecx the pass. A frame now
//! and then finds the depth pre-pass's empty: all that is drawn at EQUAL depth after it is missing.

use std::collections::{BTreeMap, HashMap};
use std::sync::atomic::{AtomicU64, Ordering};

/// (pass, items, view, context, microseconds since the start, the callers)
type Seen = (i32, u64, u64, u64, u64, [u64; 6]);
static FRAMES: parking_lot::Mutex<BTreeMap<u64, Vec<Seen>>> = parking_lot::Mutex::new(BTreeMap::new());
/// The items of each (pass, its call in the frame) in the frame before.
static LAST: parking_lot::Mutex<Option<HashMap<(i32, usize), (u64, u64)>>> = parking_lot::Mutex::new(None);
static SAID: AtomicU64 = AtomicU64::new(0);

fn us() -> u64 {
    static T: std::sync::OnceLock<std::time::Instant> = std::sync::OnceLock::new();
    T.get_or_init(std::time::Instant::now).elapsed().as_micros() as u64
}

fn items(view: u64, pass: i32) -> u64 {
    let a = (view + 0x178).wrapping_add_signed(40 * pass as i64);
    let q = |a: u64| unsafe { (a as *const u64).read_volatile() };
    q(a + 8).wrapping_sub(q(a)) / 0x20
}

/// The title's submit of a frame (eboot+0xa18840, `gamestep::submit_hook`'s caller; `o` its
/// object): it waits for each job counter of the vector at +0x10 to be 0, then submits the
/// contexts of the vector at +0x208. By the frame's number: when, each counter's place and value
/// at the flip's submit, and the contexts.
type Submit = (u32, u64, Vec<(u64, u64)>, Vec<u64>);
static SUBMITS: parking_lot::Mutex<std::collections::VecDeque<Submit>> = parking_lot::Mutex::new(std::collections::VecDeque::new());

pub fn submit_note(o: u64, frame: u32) {
    let q = |a: u64| unsafe { (a as *const u64).read_volatile() };
    let vec = |a: u64| -> Vec<u64> {
        let (b, e) = (q(a), q(a + 8));
        if b == 0 || e < b || e - b > 8 * 256 { Vec::new() } else { (b..e).step_by(8).map(q).collect() }
    };
    masks_check(frame);
    let counters = vec(o + 0x10).into_iter().map(|c| (c, if c != 0 { q(c) } else { u64::MAX })).collect();
    let mut g = SUBMITS.lock();
    g.push_back((frame, us(), counters, vec(o + 0x208)));
    if g.len() > 8 {
        g.pop_front();
    }
}

/// The last submits kept, for `passes_flip`.
pub fn submits() -> String {
    let g = SUBMITS.lock();
    g.iter()
        .map(|(f, t, c, x)| {
            let c: Vec<String> = c.iter().map(|(a, v)| format!("{:x}={v}", a & 0xff_ffff)).collect();
            let x: Vec<String> = x.iter().map(|a| format!("{:x}", a & 0xff_ffff)).collect();
            format!(" [{f} at {t}: {} counters {}; contexts {}]", c.len(), c.join(" "), x.join(" "))
        })
        .collect()
}

pub extern "C" fn draws_hook(regs: *const u64, _arg: u32) {
    let r = |i: usize| unsafe { *regs.add(i) };
    let (view, ctx, pass) = (r(6), r(2), r(1) as i32);
    let n = items(view, pass);
    let f = crate::hle::libs::videoout::QUEUED_FLIP.load(Ordering::Relaxed);
    event(7, ctx, (pass as u64) << 32 | n, val(r(4)));
    let k = {
        let mut g = FRAMES.lock();
        let v = g.entry(f).or_default();
        let k = v.iter().filter(|x| x.0 == pass).count();
        v.push((pass, n, view, ctx, us(), chain(regs)));
        while g.len() > 8 {
            g.pop_first();
        }
        k
    };
    let was = LAST.lock().get_or_insert_with(Default::default).insert((pass, k), (f, n));
    if f > 1500 && was.is_some_and(|(wf, wn)| wf + 4 > f && wn > 200 && n * 4 < wn) && SAID.fetch_add(1, Ordering::Relaxed) < 60 {
        let t = std::time::Instant::now();
        while items(view, pass) == n && t.elapsed().as_micros() < 4000 {
            std::hint::spin_loop();
        }
        crate::info!("passlist: title flip {f}: pass {pass} (call {k}) of view {view:#x} has {n} objects, {} the frame before; {} after {} us", was.map_or(0, |x| x.1), items(view, pass), t.elapsed().as_micros());
    }
}

/// The frames kept near title flip `f`, for `passes_flip`.
pub fn frames(f: u64) -> String {
    let base = crate::pcsettings::convar::base();
    FRAMES
        .lock()
        .iter()
        .filter(|(k, _)| **k + 4 > f && **k < f + 4)
        .map(|(k, v)| {
            let t0 = v.first().map_or(0, |x| x.4);
            let v: Vec<String> = v.iter().filter(|x| x.1 > 0 || x.0 < 4).map(|x| format!("{}:{}@{:x}+{}<{}", x.0, x.1, x.3 >> 4 & 0xfffff, x.4 - t0, x.5.iter().map(|a| format!("{:x}", a.wrapping_sub(base) & 0xffff_ffff)).collect::<Vec<_>>().join("<"))).collect();
            format!(" [{k} at {t0}: {}]", v.join(" "))
        })
        .collect()
}

/// The job counters' events (hooks 67-70), a ring: [microseconds, kind (1 a job's end, 2 made, 3
/// made for a group, 4 given back, 5 a frame's submit), the counter, its value before (an end, a
/// return) or its new one, the job's function or the caller, the thread].
const EVENTS: usize = 1 << 17;
static RING: [[AtomicU64; 6]; EVENTS] = [const { [const { AtomicU64::new(0) }; 6] }; EVENTS];
static AT: AtomicU64 = AtomicU64::new(0);

fn event(kind: u64, counter: u64, value: u64, who: u64) {
    static TIDS: AtomicU64 = AtomicU64::new(1);
    thread_local!(static TID: u64 = TIDS.fetch_add(1, Ordering::Relaxed));
    let e = &RING[AT.fetch_add(1, Ordering::Relaxed) as usize % EVENTS];
    for (c, v) in e.iter().zip([us(), kind, counter, value, who, TID.with(|t| *t)]) {
        c.store(v, Ordering::Relaxed);
    }
}

fn val(a: u64) -> u64 {
    unsafe { (a as *const u64).read_volatile() }
}

/// A job's function; for the title's common wrapper (eboot+0xa19200) the one within its closure.
fn job_function(job: u64) -> u64 {
    if val(job + 8) != 0 || val(job + 0x10) != 0 {
        return val(job + 0x10);
    }
    let f = val(job + 0x50);
    if f.wrapping_sub(crate::pcsettings::convar::base()) == 0xa1_9200 {
        return val(val(job + 0x48).wrapping_add(val(job + 0x58)) + 0x18);
    }
    f
}

pub extern "C" fn job_end_hook(regs: *const u64, _arg: u32) {
    let job = unsafe { *regs.add(14) };
    let f = job_function(job);
    for c in [val(job + 0x98), val(job + 0xa0)] {
        if c != 0 {
            event(1, c, val(c), f);
        }
    }
}

pub extern "C" fn counter_made_hook(regs: *const u64, _arg: u32) {
    let r = |i: usize| unsafe { *regs.add(i) };
    event(2, r(0), r(3), val(r(5) + 8));
}

pub extern "C" fn counter_group_hook(regs: *const u64, _arg: u32) {
    let r = |i: usize| unsafe { *regs.add(i) };
    event(3, r(1), r(0), val(r(5) + 8));
}

pub extern "C" fn counter_free_hook(regs: *const u64, _arg: u32) {
    let r = |i: usize| unsafe { *regs.add(i) };
    let c = val(r(6));
    if c != 0 {
        event(4, c, val(c), val(r(4)));
    }
}

pub extern "C" fn wait_done_hook(regs: *const u64, _arg: u32) {
    let r = |i: usize| unsafe { *regs.add(i) };
    event(5, r(15), val(r(15)), val(r(4) + 56));
    if r(14) == 1 {
        flag_watch(r(15));
    }
}

/// The flags waited on to be 1 (the GPU's word that the masks are there), watched by a thread of
/// their own: each change is an event.
fn flag_watch(a: u64) {
    static FLAGS: [AtomicU64; 32] = [const { AtomicU64::new(0) }; 32];
    static ON: std::sync::Once = std::sync::Once::new();
    for f in &FLAGS {
        match f.compare_exchange(0, a, Ordering::Relaxed, Ordering::Relaxed) {
            Ok(_) => break,
            Err(x) if x == a => return,
            Err(_) => {}
        }
    }
    ON.call_once(|| {
        std::thread::spawn(|| {
            let mut was = [u64::MAX; 32];
            loop {
                for (f, w) in FLAGS.iter().zip(&mut was) {
                    let a = f.load(Ordering::Relaxed);
                    if a != 0 {
                        let v = val(a);
                        if v != *w {
                            event(11, a, v, 0);
                            *w = v;
                        }
                    }
                }
                std::thread::sleep(std::time::Duration::from_micros(5));
            }
        });
    });
}

pub extern "C" fn cond_a_hook(regs: *const u64, _arg: u32) {
    cond_met(regs, 0xa8);
}

pub extern "C" fn cond_b_hook(regs: *const u64, _arg: u32) {
    cond_met(regs, 0xc0);
}

/// A waiting job's condition met by a notice (counter, value): the title does not read the counter
/// again. One given back and handed out anew between the decrement and its notice lets a job of
/// the new use start before its time.
fn cond_met(regs: *const u64, at: u64) {
    let r = |i: usize| unsafe { *regs.add(i) };
    let (job, told) = (r(6), r(1));
    let c = val(job + at);
    let now = val(c);
    event(6, c, told, job_function(job));
    static MET: AtomicU64 = AtomicU64::new(0);
    static STALE: AtomicU64 = AtomicU64::new(0);
    let met = MET.fetch_add(1, Ordering::Relaxed);
    if now != told {
        let k = STALE.fetch_add(1, Ordering::Relaxed);
        if k < 200 {
            let base = crate::pcsettings::convar::base();
            let f = crate::hle::libs::videoout::QUEUED_FLIP.load(Ordering::Relaxed);
            crate::info!("passlist: title flip {f}: a notice of {told} for {:x} that holds {now}: job {:x} {:x}, {k} of {met}", c & 0xff_ffff, val(job + 0x10).wrapping_sub(base), val(job + 0x50).wrapping_sub(base));
        }
    }
}

pub extern "C" fn told_hook(regs: *const u64, _arg: u32) {
    let r = |i: usize| unsafe { *regs.add(i) };
    event(8, r(7), r(6), val(r(4)));
}

/// The masks read since the last submit: (place, words, bits then, words then, microseconds, pass).
type Mask = (u64, usize, u32, Vec<u64>, u64, u64);
static MASKS: parking_lot::Mutex<Vec<Mask>> = parking_lot::Mutex::new(Vec::new());

fn mask(p: u64, n: usize) -> (u32, Vec<u64>) {
    let v: Vec<u64> = (0..n as u64).map(|i| val(p + 8 * i)).collect();
    (v.iter().map(|x| x.count_ones()).sum(), v)
}

pub extern "C" fn mask_read_hook(regs: *const u64, _arg: u32) {
    let r = |i: usize| unsafe { *regs.add(i) };
    let (batch, p, pass) = (r(7), r(6), r(2));
    let n = (val(batch) as u32 as usize).div_ceil(64).min(4096);
    let (bits, v) = mask(p, n);
    event(9, p, (pass << 32) | bits as u64, val(r(4)));
    MASKS.lock().push((p, n, bits, v, us(), pass));
}

/// The masks' places made lately (a ring), for `mask_written`.
static PLACES: [AtomicU64; 64] = [const { AtomicU64::new(0) }; 64];

/// A dispatch of the walk that writes `ranges`: one over a mask of the title's is told, with its
/// program and queue.
pub fn mask_written(ranges: &[(u64, u64)], queue: u32, prog: u64) {
    static N: AtomicU64 = AtomicU64::new(0);
    if N.load(Ordering::Relaxed) > 60 {
        return;
    }
    for &(a, n) in ranges {
        if PLACES.iter().any(|p| (a..a + n).contains(&p.load(Ordering::Relaxed))) {
            let k = N.fetch_add(1, Ordering::Relaxed);
            crate::info!("passlist: a mask's range [{a:#x}, +{n:#x}) written by {prog:016x} on queue {queue:#x} ({k})");
        }
    }
}

pub extern "C" fn mask_made_hook(regs: *const u64, _arg: u32) {
    let r = |i: usize| unsafe { *regs.add(i) };
    static P: AtomicU64 = AtomicU64::new(0);
    PLACES[P.fetch_add(1, Ordering::Relaxed) as usize % 64].store(r(2), Ordering::Relaxed);
    event(10, r(2), 0, 0);
    consts_note(val(r(3) + 0xd0));
}

/// The decal walks made lately, after their wait for the GPU: (microseconds, section, mask, decals, the title's
/// label then, how the wait went, the mask's words).
type Walk = (u64, u32, u64, u32, u64, u64, Vec<u32>);
static WALKS: parking_lot::Mutex<std::collections::VecDeque<Walk>> = parking_lot::Mutex::new(std::collections::VecDeque::new());

fn words(p: u64, decals: u32) -> Vec<u32> {
    (0..(decals as u64).div_ceil(32).min(64)).map(|i| unsafe { ((p + 4 * i) as *const u32).read_volatile() }).collect()
}

pub fn decal_walk(section: u32, mask: u64, decals: u32, ctx: u64) {
    consts_again();
    let how = crate::native_rt::exec::WAIT_HOW.with(|c| c.get());
    let label = val(val(ctx + 0x120) + 0x200);
    let mut g = WALKS.lock();
    g.push_back((us(), section, mask, decals, label, how, words(mask, decals)));
    while g.len() > 80 {
        g.pop_front();
    }
}

/// The words each of the decals' culls was dispatched with: (microseconds, by which path, flip, groups, words, the loads
/// the GPU copies over them, all its loads with what their memory holds then).
type Cull = (u64, u32, u64, u32, Vec<u32>, Vec<(u32, u64, u32)>, Vec<(u32, u64, u32, Vec<u32>)>);
static CULLS: parking_lot::Mutex<std::collections::VecDeque<Cull>> = parking_lot::Mutex::new(std::collections::VecDeque::new());

/// Their constants (0x160 bytes at the address in words 34 and 35): as the executor recorded the dispatch, as the GPU had
/// them right before it (a probe), and as they are each time the title walks masks after: (when, flip, place, who, words).
static CONST_SEEN: parking_lot::Mutex<std::collections::VecDeque<(u64, u64, u64, &'static str, Vec<u32>)>> = parking_lot::Mutex::new(std::collections::VecDeque::new());

fn const_seen(flip: u64, at: u64, who: &'static str, w: Vec<u32>) {
    let mut g = CONST_SEEN.lock();
    // (The same words again: not told twice.)
    if g.iter().rev().take(200).find(|e| e.1 == flip && e.2 == at).is_some_and(|e| e.4 == w && who == "later") {
        return;
    }
    g.push_back((us(), flip, at, who, w));
    while g.len() > 2400 {
        g.pop_front();
    }
}

pub fn const_probe(flip: u64, at: u64, b: &[u8]) {
    const_seen(flip, at, "gpu", b.chunks_exact(4).map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect());
}

pub fn const_place(rec: &[u32]) -> u64 {
    if rec.len() > 35 { rec[34] as u64 | (rec[35] as u64) << 32 } else { 0 }
}

/// The title's frame constants the cull reads the eye's place from (words 74 and 75, + 0x2d0; from 0x2b0 on, 24 words).
pub fn eye_place(rec: &[u32]) -> u64 {
    let p = if rec.len() > 75 { rec[74] as u64 | (rec[75] as u64) << 32 } else { 0 };
    if p > 0x1000 { p + 0x2b0 } else { 0 }
}

/// Writes of the walk over the eye's place: who, on which queue, as the walk met them (`DS_LISTS_CHECK`).
static EYE: AtomicU64 = AtomicU64::new(0);
static EYE_W: parking_lot::Mutex<std::collections::VecDeque<String>> = parking_lot::Mutex::new(std::collections::VecDeque::new());

/// Where the eye's place is (0: not met yet).
pub fn eye_at() -> u64 {
    EYE.load(Ordering::Relaxed)
}

pub fn eye_write(what: &str, a: u64, n: u64, queue: u32, flip: u64, words: &[u32]) {
    let e = EYE.load(Ordering::Relaxed);
    if e == 0 || a >= e + 96 || a + n <= e {
        return;
    }
    let mut g = EYE_W.lock();
    let w: Vec<u32> = words.iter().copied().take(8).collect();
    g.push_back(format!("eye {} flip {flip} {what} [{a:x}, +{n:x}) queue {queue:x} {w:x?}", us()));
    while g.len() > 700 {
        g.pop_front();
    }
}

/// A copy over the eye's place, told whole (`DS_CULL_PROBE=2`).
pub fn eye_told(flip: u64, words: &[u32]) {
    let mut g = EYE_W.lock();
    g.push_back(format!("copied {} flip {flip} {words:x?}", us()));
}

fn consts_again() {
    let v: Vec<(u64, u64)> = CULLS.lock().iter().rev().take(40).map(|c| (c.2, const_place(&c.4))).collect();
    for (flip, at) in v {
        if at > 0x1000 {
            const_seen(flip, at, "later", (0..88).map(|i| val32(at + 4 * i)).collect());
        }
    }
}

pub fn cull_words(how: u32, prog: u64, flip: u64, rec: &[u32], own: &[(u32, u64, u32)], loads: &[(u32, u64, u32)], groups: u32) -> bool {
    if prog == 0xba3c_8ba8_5510_a636 && crate::native_rt::shadow::lists_check_on() {
        let now = loads.iter().map(|&(at, a, n)| (at, a, n, if a & 3 == 0 { (0..n.min(64) as u64).map(|i| val32(a + 4 * i)).collect() } else { Vec::new() })).collect();
        let at = const_place(rec);
        if at > 0x1000 {
            const_seen(flip, at, "recorded", (0..88).map(|i| val32(at + 4 * i)).collect());
        }
        let eye = eye_place(rec);
        if eye > 0x1000 {
            EYE.store(eye, Ordering::Relaxed);
            const_seen(flip, eye, "recorded", (0..24).map(|i| val32(eye + 4 * i)).collect());
        }
        let mut g = CULLS.lock();
        g.push_back((us(), how, flip, groups, rec.to_vec(), own.to_vec(), now));
        while g.len() > 120 {
            g.pop_front();
        }
    }
    false
}

pub fn val32(a: u64) -> u32 {
    if a < 0x1000 { 0 } else { (val(a & !7) >> (8 * (a & 4))) as u32 }
}

fn culls_file(frame: u32) {
    let Some(dir) = std::env::var_os("DS_LISTS_OUT") else { return };
    let mut s = String::new();
    for (t, how, flip, groups, rec, own, now) in CULLS.lock().iter() {
        s += &format!("cull {t} {how} {flip} {groups}\nrec {rec:x?}\nown {own:x?}\n");
        for (at, a, n, v) in now {
            s += &format!("load {at} {a:x} {n} {v:x?}\n");
        }
    }
    for l in EYE_W.lock().iter() {
        s += l;
        s += "\n";
    }
    for (t, flip, at, who, w) in CONST_SEEN.lock().iter() {
        s += &format!("const {t} {flip} {at:x} {who} {w:x?}\n");
    }
    let _ = std::fs::write(std::path::Path::new(&dir).join(format!("culls_{frame}.txt")), s);
}

/// A bad frame's walks: how each waited, and its masks read again 5, 15 and 30 ms later.
fn walks_story(frame: u32) {
    let all: Vec<Walk> = WALKS.lock().iter().cloned().collect();
    let t0 = us();
    // (The last pass's, and the first of the frame's.)
    let v: Vec<Walk> = all[all.len().saturating_sub(13)..].to_vec();
    let first = all.iter().rev().take(52).last().cloned();
    if let Some(w) = first {
        crate::info!("passlist: walk of frame {frame}: the frame's first {} us before, section {} wait {:x}: {:x?}", t0 - w.0, w.1, w.5, w.6);
    }
    std::thread::spawn(move || {
        let bits = |w: &[u32]| w.iter().map(|x| x.count_ones()).sum::<u32>();
        for w in v.iter().take(20) {
            crate::info!("passlist: walk of frame {frame}: {} us before, section {} at {:x}, {} decals, label {:x}, wait {:x}, {} bits: {:x?}", t0 - w.0, w.1, w.2, w.3, w.4, w.5, bits(&w.6), w.6);
        }
        for ms in [0u64, 5, 15, 30] {
            std::thread::sleep(std::time::Duration::from_micros((ms * 1000 + t0).saturating_sub(us())));
            let now: Vec<(u32, u32)> = v.iter().take(20).map(|w| (w.1, bits(&words(w.2, w.3)))).collect();
            crate::info!("passlist: walk of frame {frame}: its masks {ms} ms after: {} bits, {now:?}", now.iter().map(|x| x.1).sum::<u32>());
            if ms == 30 {
                culls_file(frame);
            }
            if ms == 5 {
                let w = &v[0];
                crate::info!("passlist: walk of frame {frame}: section {} then: {:x?}", w.1, words(w.2, w.3));
            }
        }
    });
}

/// At a frame's submit: the masks its passes read that hold other bits now.
fn masks_check(frame: u32) {
    static N: AtomicU64 = AtomicU64::new(0);
    static M: AtomicU64 = AtomicU64::new(0);
    let v = std::mem::take(&mut *MASKS.lock());
    let bits: u32 = v.iter().map(|m| m.2).sum();
    let mut said = 0;
    for (p, n, b, was, t, pass) in &v {
        let (now, w) = mask(*p, *n);
        if w != *was && said < 8 && M.fetch_add(1, Ordering::Relaxed) < 400 {
            said += 1;
            crate::info!("passlist: frame {frame}: pass {pass}'s mask {:x} ({n} words) had {b} bits when read, {now} at the submit {} us after", p & 0xfff_ffff, us() - t);
        }
    }
    static LAST_BITS: AtomicU64 = AtomicU64::new(0);
    let last = LAST_BITS.swap(bits as u64, Ordering::Relaxed);
    if frame > 2300 && (bits as u64) * 100 < last * 80 && N.fetch_add(1, Ordering::Relaxed) < 400 {
        crate::info!("passlist: frame {frame}: {bits} bits in its {} masks, {last} the frame before: {:?}", v.len(), v.iter().map(|m| (m.5, m.2)).collect::<Vec<_>>());
        walks_story(frame);
    }
}

/// The return addresses up the caller's frames, from a function's entry.
fn chain(regs: *const u64) -> [u64; 6] {
    let r = |i: usize| unsafe { *regs.add(i) };
    let mut out = [0; 6];
    out[0] = val(r(4));
    let (mut b, low) = (r(5), r(4));
    for o in &mut out[1..] {
        if b <= low || b > low + 0x40000 || b & 7 != 0 {
            break;
        }
        *o = val(b + 8);
        b = val(b);
    }
    out
}

/// The events of the last two submits' counters within 60 ms before the first of them and until
/// now, a line a counter.
pub fn counter_story() -> Vec<String> {
    let subs: Vec<Submit> = SUBMITS.lock().iter().rev().take(2).cloned().collect();
    let base = crate::pcsettings::convar::base();
    let mut all: Vec<[u64; 6]> = RING.iter().map(|e| std::array::from_fn(|i| e[i].load(Ordering::Relaxed))).filter(|e: &[u64; 6]| e[1] != 0).collect();
    all.sort_unstable();
    let mut out = Vec::new();
    for (f, t, counters, _) in subs.iter().rev() {
        for (c, _) in counters {
            let line: Vec<String> = all
                .iter()
                .filter(|e| e[2] == *c && e[0] + 40_000 > *t && e[0] < *t + 25_000)
                .map(|e| format!("{}{}={}{}", e[0] as i64 - *t as i64, ["?", "end", "made", "group", "free", "waited", "met", "draws", "told", "read", "mask", "flag"][e[1] as usize], e[3] as i64, format_args!("({:x} t{})", e[4].wrapping_sub(base), e[5])))
                .collect();
            out.push(format!("frame {f} counter {:x}: {}", c & 0xff_ffff, line.join(" ")));
        }
    }
    // All events of the last two frames to a file (`DS_LISTS_OUT`, a folder), a line an event.
    if let (Some(dir), Some(first), Some(last)) = (std::env::var_os("DS_LISTS_OUT"), subs.last(), subs.first()) {
        let mut s = format!("frames {} at {}, {} at {}\n", first.0, first.1, last.0, last.1);
        for e in all.iter().filter(|e| e[0] + 60_000 > first.1 && e[0] < last.1 + 30_000) {
            let kind = ["?", "end", "made", "group", "free", "waited", "met", "draws", "told", "read", "mask", "flag"][e[1] as usize];
            s += &format!("{} {kind} {:x} {} {:x} t{}\n", e[0], e[2] & 0xfff_ffff, e[3] as i64, e[4].wrapping_sub(base), e[5]);
        }
        let _ = std::fs::write(std::path::Path::new(&dir).join(format!("story_{}.txt", last.0)), s);
    }
    out
}

/// The executor's runs of the programs that make the decals' masks and of the waits on labels
/// between them: [microseconds, what (1 the occluders' depth, 2 its pyramid, 3 the decals' cull, 4
/// a wait passed), the queue, the flip, the label, its reference, its own value, the walk's].
static RUNS: [[AtomicU64; 8]; 1 << 15] = [const { [const { AtomicU64::new(0) }; 8] }; 1 << 15];
static RUNS_AT: AtomicU64 = AtomicU64::new(0);

fn run_note(e: [u64; 8]) {
    let r = &RUNS[RUNS_AT.fetch_add(1, Ordering::Relaxed) as usize % RUNS.len()];
    for (c, v) in r.iter().zip(e) {
        c.store(v, Ordering::Relaxed);
    }
}

pub fn ran(prog: u64, queue: u32, flip: u64) {
    let what = match prog {
        0x7378_180a_550a_36aa => 1,
        0x1cac_67e8_7df2_1077 => 2,
        0xba3c_8ba8_5510_a636 => 3,
        _ => return,
    };
    run_note([us(), what, queue as u64, flip, 0, 0, 0, 0]);
}

pub fn waited(addr: u64, queue: u32, flip: u64, reference: u64, own: Option<u64>, walk: Option<u64>) {
    run_note([us(), 4, queue as u64, flip, addr, reference, own.unwrap_or(u64::MAX), walk.unwrap_or(u64::MAX)]);
}

/// The last ~70 ms of them, runs of the same put together, a line a flip.
pub fn runs_story() -> Vec<String> {
    let now = us();
    let mut v: Vec<[u64; 8]> = RUNS.iter().map(|e| std::array::from_fn(|i| e[i].load(Ordering::Relaxed))).filter(|e: &[u64; 8]| e[1] != 0 && e[0] + 70_000 > now).collect();
    v.sort_unstable();
    let mut out: Vec<(u64, String)> = Vec::new();
    let mut i = 0;
    while i < v.len() {
        let e = v[i];
        let mut j = i + 1;
        while j < v.len() && e[1] != 4 && v[j][1..4] == e[1..4] {
            j += 1;
        }
        let t = e[0] as i64 - now as i64;
        let what = match e[1] {
            1 => format!(" [{t} q{:x} occluders x{}]", e[2] as u32, j - i),
            2 => format!(" [{t} q{:x} PYRAMID x{}]", e[2] as u32, j - i),
            3 => format!(" [{t} q{:x} CULL x{}]", e[2] as u32, j - i),
            _ => format!(" {t}:q{:x}~{:x}/{:x}/{:x}/{:x}", e[2] as u32, e[4] & 0xfff_ffff, e[5] as u32, e[6] as u32, e[7] as u32),
        };
        if out.last().is_none_or(|l| l.0 != e[3]) {
            out.push((e[3], format!("flip {}:", e[3])));
        }
        if let Some(l) = out.last_mut() {
            l.1 += &what;
        }
        i = j;
    }
    out.into_iter().map(|x| x.1).collect()
}

/// Where the dispatch about to run stands to the pyramid: 1 the first after its making, 2 the first
/// of the decals' culls, 3 the first after them, 0 none of these.
pub fn hiz_place(prog: u64) -> u8 {
    static LAST: AtomicU64 = AtomicU64::new(0);
    let what = match prog {
        0x1cac_67e8_7df2_1077 => 2,
        0xba3c_8ba8_5510_a636 => 3,
        _ => 1,
    };
    let was = LAST.swap(what, Ordering::Relaxed);
    match (was, what) {
        (_, 3) if was != 3 => 2,
        (2, 1) => 1,
        (3, 1 | 2) => 3,
        _ => 0,
    }
}

type Hiz = (u64, u8, u64, Vec<f32>);
static HIZ: parking_lot::Mutex<std::collections::VecDeque<Hiz>> = parking_lot::Mutex::new(std::collections::VecDeque::new());

pub fn hiz_seen(at: u8, flip: u64, b: &[u8]) {
    let v: Vec<f32> = b.chunks_exact(4).map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect();
    let mut g = HIZ.lock();
    g.push_back((us(), at, flip, v));
    while g.len() > 10 {
        g.pop_front();
    }
}

/// The pyramids seen last, for a bad flip.
pub fn hiz_story() -> Vec<String> {
    let at_name = |at: u8| ["?", "made", "culled by", "after the cull"][at.min(3) as usize];
    let mut out: Vec<String> = Vec::new();
    for (t, at, f, v) in HIZ.lock().iter() {
        if v.len() <= 32 {
            out.push(format!("{} at {t} flip {f}: {}", at_name(*at), v.iter().map(|x| format!("{x:.4}")).collect::<Vec<_>>().join(" ")));
        } else if let Some(dir) = std::env::var_os("DS_LISTS_OUT") {
            // (A larger level to a file, for a picture: `hiz_<flip>_<place>.f32`.)
            let b: Vec<u8> = v.iter().flat_map(|x| x.to_le_bytes()).collect();
            let _ = std::fs::write(std::path::Path::new(&dir).join(format!("hiz_{f}_{at}_{}.f32", v.len())), b);
            out.push(format!("{} at {t} flip {f}: {} values, {:.4} on average", at_name(*at), v.len(), v.iter().sum::<f32>() / v.len() as f32));
        }
    }
    out
}

/// The decals' cull constants (0x160 bytes at [context + 0xd0]) of the frame's first mask, the last
/// frames'.
static CONSTS: parking_lot::Mutex<std::collections::VecDeque<(u64, Vec<f32>)>> = parking_lot::Mutex::new(std::collections::VecDeque::new());

fn consts_note(p: u64) {
    let v: Vec<f32> = (0..88).map(|i| unsafe { ((p + 4 * i) as *const f32).read_volatile() }).collect();
    let mut g = CONSTS.lock();
    let t = us();
    if g.back().is_some_and(|e| e.0 + 4000 > t) {
        return;
    }
    g.push_back((t, v));
    while g.len() > 4 {
        g.pop_front();
    }
}

pub fn consts_story() -> Vec<String> {
    CONSTS.lock().iter().map(|(t, v)| format!("constants at {t}: {}", v.iter().map(|x| format!("{x:.4}")).collect::<Vec<_>>().join(" "))).collect()
}
