//! The title's store of named properties (native arm64 process): four tables (bools, integers,
//! floats and handles) that job threads search without a lock while the main thread adds to them.
//!
//! A table that is full moves: the title allocates a larger array, frees the old one and writes
//! the new begin and end. A reader that takes the old begin and the new end (eboot+0x14a067c and
//! some 130 places like it) then walks from one array to the other until it meets memory nobody
//! has: the rare crash in L_14a0610 at a level's load (2026-12-24: the end was in the new array,
//! the walk had left the heap of the old one). The title reserves 32 and 16 entries when it makes
//! the store and its levels hold more, so the tables move a few times in every run.
//!
//! The tables get room for `ROOM` entries at the first frame that has the store, before any level:
//! they never move after it. The arrays come from the title's own allocator, so its own frees fit
//! them; the old ones are left alone (a reader may still be in them; less than 1 KiB each).

use std::sync::atomic::{AtomicU64, Ordering::Relaxed};

/// The store in use (module-relative; the title keeps a list of them and this as its newest).
const CURRENT: u64 = 0x2f87a18;
/// The title's allocator call: (allocator, bytes, flags) -> address.
const ALLOC: u64 = 0x7f4290;
/// The tables: offset of begin (end, capacity's end and the allocator follow), bytes an entry.
const TABLES: [(u64, u64); 4] = [(0x18, 12), (0x40, 12), (0x68, 20), (0x90, 12)];
const ROOM: u64 = 4096;

/// The store whose tables have their room, the tables' places and the most entries noted.
static DONE: AtomicU64 = AtomicU64::new(0);
static PLACE: [AtomicU64; 4] = [const { AtomicU64::new(0) }; 4];
static MOST: [AtomicU64; 4] = [const { AtomicU64::new(64) }; 4];

fn rd(a: u64) -> u64 {
    unsafe { (a as *const u64).read_volatile() }
}

fn wr(a: u64, v: u64) {
    unsafe { (a as *mut u64).write_volatile(v) }
}

/// Once a frame on the title's main thread, between its frame step and the frame's work.
pub fn on_step(base: u64) {
    if base == 0 || !crate::lifted::loaded() {
        return;
    }
    let store = rd(base + CURRENT);
    if store == 0 {
        return;
    }
    if DONE.load(Relaxed) != store {
        DONE.store(store, Relaxed);
        reserve(base, store);
        return;
    }
    for (i, &(at, size)) in TABLES.iter().enumerate() {
        let (begin, end) = (rd(store + at), rd(store + at + 8));
        if PLACE[i].load(Relaxed) != begin {
            PLACE[i].store(begin, Relaxed);
            crate::warn!("the title's property table {i} moved ({} entries): a reader may miss it", end.wrapping_sub(begin) / size);
        }
        let n = end.wrapping_sub(begin) / size;
        if n > MOST[i].load(Relaxed) {
            MOST[i].store(n * 2, Relaxed);
            crate::info!("the title's property table {i}: {n} entries of {}", rd(store + at + 16).wrapping_sub(begin) / size);
        }
    }
}

fn reserve(base: u64, store: u64) {
    let mut had = [0u64; 4];
    for (i, &(at, size)) in TABLES.iter().enumerate() {
        let (begin, end, cap) = (rd(store + at), rd(store + at + 8), rd(store + at + 16));
        let used = end.wrapping_sub(begin);
        had[i] = used / size;
        PLACE[i].store(begin, Relaxed);
        if begin > end || end > cap || used % size != 0 || cap - begin >= ROOM * size {
            crate::warn!("the title's property table {i} left as it is ({begin:#x}, {end:#x}, {cap:#x})");
            continue;
        }
        let new = crate::lifted::guest_call(base + ALLOC, &[store + at + 24, ROOM * size, 0]);
        if new == 0 {
            crate::warn!("no memory for the title's property table {i}");
            continue;
        }
        unsafe { std::ptr::copy_nonoverlapping(begin as *const u8, new as *mut u8, used as usize) };
        std::sync::atomic::fence(std::sync::atomic::Ordering::Release);
        wr(store + at, new);
        wr(store + at + 8, new + used);
        wr(store + at + 16, new + ROOM * size);
        PLACE[i].store(new, Relaxed);
    }
    crate::info!("the title's property tables have room for {ROOM} entries each (they held {had:?}): they no longer move under their readers");
}
