//! `DS_TEST_WRITE_TRAP=<hex lo>:<hex hi>` (a test, macOS): who writes a range of guest memory, and
//! when against the title's hand-overs and the walk. The range is made read-only at each hand-over;
//! the first write to each 16 KiB page after it is noted with its code's place and callers, and the
//! page made writable again. `dump` logs the notes of one page.

use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering::*};

const N: usize = 1 << 16;
const PAGE: u64 = 16384;

#[derive(Clone, Copy)]
struct Note {
    ns: u64,
    addr: u64,
    pc: [u64; 6],
    handed: u64,
    walking: u64,
    tid: u64,
}

static LO: AtomicU64 = AtomicU64::new(0);
static HI: AtomicU64 = AtomicU64::new(0);
static AT: AtomicUsize = AtomicUsize::new(0);
static mut NOTES: [Note; N] = [Note { ns: 0, addr: 0, pc: [0; 6], handed: 0, walking: 0, tid: 0 }; N];

unsafe extern "C" fn fault(addr: u64, pc: u64, lr: u64, fp: u64) -> i32 {
    let (lo, hi) = (LO.load(Relaxed), HI.load(Relaxed));
    if addr < lo || addr >= hi {
        return 0;
    }
    let mut n = Note { ns: super::shadow::hand_clock_ns(), addr, pc: [pc, lr, 0, 0, 0, 0], handed: super::shadow::handed(), walking: super::shadow::walking(), tid: unsafe { libc::pthread_self() as u64 } };
    let mut f = fp;
    for k in 2..6 {
        if f < 0x1_0000 || f & 15 != 0 {
            break;
        }
        unsafe {
            n.pc[k] = *((f + 8) as *const u64) & 0xffff_ffff_ffff;
            f = *(f as *const u64);
        }
    }
    let i = AT.fetch_add(1, Relaxed) % N;
    unsafe {
        (&raw mut NOTES as *mut Note).add(i).write(n);
        libc::mprotect((addr & !(PAGE - 1)) as *mut libc::c_void, PAGE as usize, libc::PROT_READ | libc::PROT_WRITE);
    }
    1
}

/// The range made read-only (at a hand-over).
pub fn arm() {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    let on = *ON.get_or_init(|| {
        let Some((lo, hi)) = std::env::var("DS_TEST_WRITE_TRAP").ok().and_then(|v| {
            let (a, b) = v.split_once(':')?;
            Some((u64::from_str_radix(a, 16).ok()? & !(PAGE - 1), u64::from_str_radix(b, 16).ok()?.next_multiple_of(PAGE)))
        }) else { return false };
        HI.store(hi, Relaxed);
        LO.store(lo, Relaxed);
        winshim::win32::veh::TEST_FAULT.store(fault as usize, Release);
        crate::warn!("DS_TEST_WRITE_TRAP: the writes to {lo:#x}..{hi:#x} noted (a test)");
        true
    });
    let (lo, hi) = (LO.load(Relaxed), HI.load(Relaxed));
    if on && crate::mem::readable(lo, hi - lo) {
        unsafe { libc::mprotect(lo as *mut libc::c_void, (hi - lo) as usize, libc::PROT_READ) };
    }
}

/// The last notes of the page of `a`, `most` of them.
pub fn dump(a: u64, most: usize) {
    if HI.load(Relaxed) == 0 {
        return;
    }
    let (end, page) = (AT.load(Relaxed), a & !(PAGE - 1));
    let now = super::shadow::hand_clock_ns();
    let mut v: Vec<Note> = (end.saturating_sub(N)..end).map(|i| unsafe { (&raw const NOTES as *const Note).add(i % N).read() }).filter(|n| n.addr & !(PAGE - 1) == page).collect();
    let k = v.len().saturating_sub(most);
    v.drain(..k);
    for n in v {
        let pcs: Vec<String> = n.pc.iter().filter(|&&p| p != 0).map(|&p| crate::exception::host_symbol(p)).collect();
        crate::warn!("write trap: {:#x} written {:.2} ms ago (handed over {}, walking {}), thread {:x}: {}", n.addr, now.saturating_sub(n.ns) as f64 / 1e6, n.handed, n.walking, n.tid & 0xffffff, pcs.join(" < "));
    }
}
