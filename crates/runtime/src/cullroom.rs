//! Room for the title's list of index-culled draws (native arm64 process).
//!
//! The title culls the triangles of the main picture's meshes on the GPU ("XPR Index Cull",
//! eboot+0xab6540). For every visible part of a mesh its jobs write a record (32 bytes) and a table
//! of pointers (40 bytes) into two arrays made once with the renderer (eboot+0x902e9b and +0x902ed5),
//! and the GPU writes the draw's arguments (20 bytes) into a third. All three hold 15,000 entries,
//! and nothing checks the count: after some jumps between two levels a frame has more parts than
//! that. The records then run into the tables, which lie right behind them, and the tables into
//! whatever the title's heap has next: the rare crashes at level loads in the heap's own lists, in
//! `L_8032b0` and in `L_1d0cbf0` (traced 2026-12-28 with `DS_TEST_WRITE_TRAP`: records 15,029 and
//! 15,030 in the place of the tables).
//!
//! At the first frame that has the renderer the three arrays are made anew with `ROOM` entries, from
//! the title's own allocator, so its own frees fit them. The old ones are left alone (a frame under
//! way may still use them; 1.4 MB). The GPU's view of the arguments still ends at entry 15,000 (the
//! title's code says so): the parts past it are not drawn in such a frame, their arguments stay 0.
//!
//! `DS_CULL_ROOM=0`: as the title has it; `=<n>`: n entries.

use std::sync::atomic::{AtomicU64, Ordering::Relaxed};

/// The title's renderer object (module-relative pointer to it).
const RENDERER: u64 = 0x2f65f58;
/// In it: arguments, (indices,) records, tables; bytes an entry.
const ARRAYS: [(u64, u64); 3] = [(0xde0, 20), (0xdf0, 32), (0xdf8, 40)];
/// The title's allocator call: (bytes, heap, alignment, flags) -> address; the arrays' heap.
const ALLOC: u64 = 0x7f9cf0;
const HEAP: u64 = 0x2ea0d18;
const TITLES: u64 = 15_000;
const ROOM: u64 = 65_536;

static DONE: AtomicU64 = AtomicU64::new(0);
/// The records' array, its entries, and the most entries noted in the log.
static RECORDS: AtomicU64 = AtomicU64::new(0);
static ENTRIES: AtomicU64 = AtomicU64::new(0);
static MOST: AtomicU64 = AtomicU64::new(0);

fn rd(a: u64) -> u64 {
    unsafe { (a as *const u64).read_volatile() }
}

/// Once a frame on the title's main thread, between its frame step and the frame's work.
pub fn on_step(base: u64) {
    if base == 0 || !crate::lifted::loaded() {
        return;
    }
    let r = rd(base + RENDERER);
    if r == 0 {
        return;
    }
    if DONE.load(Relaxed) != r {
        if ARRAYS.iter().any(|&(at, _)| rd(r + at) == 0) {
            return;
        }
        DONE.store(r, Relaxed);
        reserve(base, r);
        return;
    }
    watch();
    dump();
    crate::giread::log_scene();
}

fn reserve(base: u64, r: u64) {
    let room = std::env::var("DS_CULL_ROOM").ok().and_then(|v| v.parse::<u64>().ok()).unwrap_or(ROOM);
    RECORDS.store(0, Relaxed);
    if room <= TITLES {
        crate::info!("the title's culled draws keep their room of {TITLES} (DS_CULL_ROOM={room})");
        return;
    }
    let mut new = [0u64; 3];
    for (n, &(_, size)) in new.iter_mut().zip(&ARRAYS) {
        *n = crate::lifted::guest_call(base + ALLOC, &[room * size, base + HEAP, 16, 0]);
        if *n == 0 {
            // (What was had is not given back: a few megabytes, once.)
            crate::warn!("no memory for the title's culled draws: they keep their room of {TITLES}");
            return;
        }
        unsafe { std::ptr::write_bytes(*n as *mut u8, 0, (room * size) as usize) };
    }
    std::sync::atomic::fence(std::sync::atomic::Ordering::Release);
    for (n, &(at, _)) in new.iter().zip(&ARRAYS) {
        unsafe { ((r + at) as *mut u64).write_volatile(*n) };
    }
    ENTRIES.store(room, Relaxed);
    MOST.store(TITLES / 4, Relaxed);
    RECORDS.store(new[1], Relaxed);
    crate::info!("the title's culled draws have room for {room} (it gives them {TITLES} and does not check)");
}

/// The most entries a frame ever used: the array began as zeros and an entry holds its own number
/// (+0x14), so the used ones are found by halving. Noted as it grows, and when it passes the
/// title's own room.
fn watch() {
    let rec = RECORDS.load(Relaxed);
    if rec == 0 {
        return;
    }
    let used = |i: u64| unsafe { ((rec + i * 32 + 0x14) as *const u32).read_volatile() } as u64 == i;
    let (most, all) = (MOST.load(Relaxed), ENTRIES.load(Relaxed));
    if !used(most) {
        return;
    }
    let (mut lo, mut hi) = (most, all);
    while hi - lo > 1 {
        let mid = lo + (hi - lo) / 2;
        if used(mid) { lo = mid } else { hi = mid }
    }
    MOST.store((lo + lo / 16 + 1).min(all - 1), Relaxed);
    if lo + 1 >= all {
        crate::warn!("the title's culled draws filled their room of {all}: the memory after it may be overwritten");
    } else if lo >= TITLES {
        crate::warn!("a frame had {} culled draws, more than the title's own room of {TITLES} (it would have overwritten its heap)", lo + 1);
    } else {
        crate::info!("a frame had {} culled draws (the title's own room: {TITLES})", lo + 1);
    }
}

/// `DS_TEST_CULL_DUMP=<folder>` (a test): the records of the frame that has twice the draws of the
/// frames before it, with those of the last frames before, as files (32 bytes a record: index
/// count, first index, two more words of the part, its place in the mesh ... its own number at
/// +0x14, the instance at +0x18).
fn dump() {
    static DIR: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();
    static LAST: parking_lot::Mutex<(u64, u32, Vec<(u64, Vec<u8>)>)> = parking_lot::Mutex::new((0, 0, Vec::new()));
    let Some(dir) = DIR.get_or_init(|| std::env::var("DS_TEST_CULL_DUMP").ok()) else { return };
    let rec = RECORDS.load(Relaxed);
    if rec == 0 {
        return;
    }
    let mut g = LAST.lock();
    g.0 += 1;
    let w = |i: u64, o: u64| unsafe { ((rec + i * 32 + o) as *const u32).read_volatile() };
    // (This frame's records: each begins where the one before it ends.)
    let (mut n, mut at) = (0u64, w(0, 0x10));
    while n < ENTRIES.load(Relaxed) && w(n, 0x14) as u64 == n && w(n, 0x10) == at && w(n, 0) != 0 {
        at = at.wrapping_add(w(n, 0));
        n += 1;
    }
    let bytes = unsafe { std::slice::from_raw_parts(rec as *const u8, n as usize * 32) }.to_vec();
    let frame = g.0;
    let before = g.2.iter().map(|(_, b)| b.len()).max().unwrap_or(0);
    if frame == 2500 {
        crate::cullread::dump_walks(&format!("{dir}/walks-normal.txt"));
    }
    let jump = frame > 2000 && n > 7000 && bytes.len() > before + before / 2;
    if jump && g.1 < 4 {
        g.1 += 1;
        crate::warn!("DS_TEST_CULL_DUMP: frame {frame} has {n} culled draws after {}", before / 32);
        for (f, b) in &g.2 {
            let _ = std::fs::write(format!("{dir}/cull-{frame}-before-{f}.bin"), b);
        }
        let _ = std::fs::write(format!("{dir}/cull-{frame}.bin"), &bytes);
        crate::cullread::dump_walks(&format!("{dir}/walks-{frame}.txt"));
    }
    g.2.push((frame, bytes));
    if g.2.len() > 6 {
        g.2.remove(0);
    }
}
