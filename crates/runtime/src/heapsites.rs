//! `DS_HEAP_SITES=<min bytes>` (diagnosis): the host heap's live
//! allocations of at least that many bytes by allocation site (the
//! requesting host frames), the largest sites logged every 20 seconds with
//! their frames named. The bookkeeping lives in static tables (no heap use
//! inside the allocator) under a spin lock; allocations made before `main`
//! read the variable go untracked, and frees of untracked blocks are
//! ignored.

use std::cell::UnsafeCell;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};

/// The smallest tracked size (0: off).
pub static MIN: AtomicUsize = AtomicUsize::new(0);

const FRAMES: usize = 20;
const SITES: usize = 8192;
const PTRS: usize = 1 << 21;
const EMPTY: usize = 0;
const GONE: usize = 1;

#[derive(Clone, Copy)]
struct Site {
    hash: u64,
    frames: [usize; FRAMES],
    n: u32,
    live: u64,
    count: u64,
    allocs: u64,
}

const NO_SITE: Site = Site { hash: 0, frames: [0; FRAMES], n: 0, live: 0, count: 0, allocs: 0 };

struct Table {
    /// (pointer, size, site + 1).
    ptrs: [(usize, usize, u32); PTRS],
    sites: [Site; SITES],
    nsites: usize,
}

struct Shared(UnsafeCell<Table>);
// (Accessed only under `LOCK`.)
unsafe impl Sync for Shared {}

static T: Shared = Shared(UnsafeCell::new(Table { ptrs: [(EMPTY, 0, 0); PTRS], sites: [NO_SITE; SITES], nsites: 0 }));
static LOCK: AtomicBool = AtomicBool::new(false);
/// [allocations not tracked (tables full), frees of blocks not found].
static MISSED: [AtomicU64; 2] = [AtomicU64::new(0), AtomicU64::new(0)];

fn lock() {
    while LOCK.compare_exchange_weak(false, true, Ordering::Acquire, Ordering::Relaxed).is_err() {
        std::hint::spin_loop();
    }
}

fn unlock() {
    LOCK.store(false, Ordering::Release);
}

fn slot(p: usize) -> usize {
    (((p >> 4) as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15) >> (64 - 21)) as usize
}

/// Every host allocation's bytes while the tracker is on (allocated less freed since it started),
/// in shards picked by the thread's stack so the allocating threads share no cache line: what the
/// heap holds live, beside what its arenas keep resident (the working set's census).
#[repr(align(64))]
struct Shard(std::sync::atomic::AtomicI64);
const SHARDS: usize = 32;
static LIVE: [Shard; SHARDS] = [const { Shard(std::sync::atomic::AtomicI64::new(0)) }; SHARDS];

/// Live bytes by the 64 MiB of address space a block starts in (the first 64 GiB; the rest in the
/// last), to match the heap's blocks to the working set's regions.
const GRANULES: usize = 1025;
/// Where the heap's segments begin (macOS: 8 TiB).
const HEAP_AT: usize = if cfg!(target_os = "macos") { 0x800_0000_0000 } else { 0 };
static BY_GRANULE: [std::sync::atomic::AtomicI64; GRANULES] = [const { std::sync::atomic::AtomicI64::new(0) }; GRANULES];

/// Counts `delta` bytes of any allocation at `p` (the tracker on).
#[inline]
pub fn count(p: *const u8, delta: i64) {
    if MIN.load(Ordering::Relaxed) != 0 {
        let x = 0u8;
        LIVE[(std::ptr::addr_of!(x) as usize >> 20) % SHARDS].0.fetch_add(delta, Ordering::Relaxed);
        BY_GRANULE[((p as usize).wrapping_sub(HEAP_AT) >> 26).min(GRANULES - 1)].fetch_add(delta, Ordering::Relaxed);
    }
}

/// Whether a block of `size` bytes is tracked.
#[inline]
pub fn tracked(size: usize) -> bool {
    let m = MIN.load(Ordering::Relaxed);
    m != 0 && size >= m
}

/// A tracked block was allocated at `p` (frames taken here).
#[cold]
pub fn note_alloc(p: *mut u8, size: usize) {
    if p.is_null() {
        return;
    }
    let mut frames = [std::ptr::null_mut::<std::ffi::c_void>(); FRAMES];
    let n = unsafe { windows_sys::Win32::System::Diagnostics::Debug::RtlCaptureStackBackTrace(2, FRAMES as u32, frames.as_mut_ptr(), std::ptr::null_mut()) } as usize;
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for f in &frames[..n] {
        h = (h ^ *f as u64).wrapping_mul(0x100_0000_01b3);
    }
    let h = h | 1;
    lock();
    let t = unsafe { &mut *T.0.get() };
    // The site.
    let mut s = (h as usize) % SITES;
    let mut site = None;
    for _ in 0..SITES {
        if t.sites[s].hash == h {
            site = Some(s);
            break;
        }
        if t.sites[s].hash == 0 {
            let e = &mut t.sites[s];
            e.hash = h;
            e.n = n as u32;
            for (k, f) in frames[..n].iter().enumerate() {
                e.frames[k] = *f as usize;
            }
            t.nsites += 1;
            site = Some(s);
            break;
        }
        s = (s + 1) % SITES;
    }
    let Some(s) = site else {
        unlock();
        MISSED[0].fetch_add(1, Ordering::Relaxed);
        return;
    };
    // The block.
    let mut k = slot(p as usize);
    for _ in 0..PTRS {
        let e = &mut t.ptrs[k];
        if e.0 == EMPTY || e.0 == GONE {
            *e = (p as usize, size, s as u32 + 1);
            let st = &mut t.sites[s];
            st.live += size as u64;
            st.count += 1;
            st.allocs += 1;
            unlock();
            return;
        }
        k = (k + 1) % PTRS;
    }
    unlock();
    MISSED[0].fetch_add(1, Ordering::Relaxed);
}

/// A tracked block at `p` is freed (or moved by a reallocation).
#[cold]
pub fn note_free(p: *mut u8) {
    lock();
    let t = unsafe { &mut *T.0.get() };
    let mut k = slot(p as usize);
    for _ in 0..PTRS {
        let e = t.ptrs[k];
        if e.0 == EMPTY {
            break;
        }
        if e.0 == p as usize {
            let st = &mut t.sites[e.2 as usize - 1];
            st.live = st.live.saturating_sub(e.1 as u64);
            st.count = st.count.saturating_sub(1);
            t.ptrs[k] = (GONE, 0, 0);
            unlock();
            return;
        }
        k = (k + 1) % PTRS;
    }
    unlock();
    MISSED[1].fetch_add(1, Ordering::Relaxed);
}

unsafe extern "C" {
    fn mi_stats_print_out(out: Option<unsafe extern "C" fn(*const std::ffi::c_char, *mut std::ffi::c_void)>, arg: *mut std::ffi::c_void);
}

static MI_TEXT: parking_lot::Mutex<String> = parking_lot::Mutex::new(String::new());

unsafe extern "C" fn mi_out(msg: *const std::ffi::c_char, _arg: *mut std::ffi::c_void) {
    if msg.is_null() {
        return;
    }
    let t = unsafe { std::ffi::CStr::from_ptr(msg) }.to_string_lossy();
    MI_TEXT.lock().push_str(&t);
}

/// mimalloc's own statistics (its OS-level lines: what it reserved,
/// committed, reset and purged).
fn mi_lines() -> String {
    MI_TEXT.lock().clear();
    unsafe { mi_stats_print_out(Some(mi_out), std::ptr::null_mut()) };
    let t = std::mem::take(&mut *MI_TEXT.lock());
    t.lines()
        .filter(|l| ["reserved", "committed", "reset", "purged", "touched", "segments", "pages", "mmaps", "heap stats", "normal", "large", "huge", "malloc req", "process"].iter().any(|k| l.trim_start().starts_with(k)))
        .map(|l| format!("\n    mimalloc: {}", l.trim_end()))
        .collect()
}

/// Logs the largest sites by live bytes.
pub fn report() {
    const TOP: usize = 40;
    let mut top = [NO_SITE; TOP];
    let (mut live, mut count, mut allocs, nsites);
    {
        lock();
        let t = unsafe { &*T.0.get() };
        live = 0u64;
        count = 0u64;
        allocs = 0u64;
        nsites = t.nsites;
        for s in t.sites.iter().filter(|s| s.hash != 0) {
            live += s.live;
            count += s.count;
            allocs += s.allocs;
            // (Insertion into the sorted top list.)
            if s.live > top[TOP - 1].live {
                let mut i = TOP - 1;
                while i > 0 && top[i - 1].live < s.live {
                    top[i] = top[i - 1];
                    i -= 1;
                }
                top[i] = *s;
            }
        }
        unlock();
    }
    let all: i64 = LIVE.iter().map(|x| x.0.load(Ordering::Relaxed)).sum();
    let mut out = format!(
        "heap sites: every allocation {:.2} GiB live (since the tracker started); {:.2} GiB live in {count} blocks ({allocs} allocated) of at least {} bytes over {nsites} sites ({} not tracked, {} frees not found); the largest:",
        all as f64 / (1u64 << 30) as f64,
        live as f64 / (1u64 << 30) as f64,
        MIN.load(Ordering::Relaxed),
        MISSED[0].load(Ordering::Relaxed),
        MISSED[1].load(Ordering::Relaxed)
    );
    // (macOS: the frames as addresses, for `atos -o <program> -l <image>`, which names inlined functions and lines too.)
    #[cfg(target_os = "macos")]
    {
        unsafe extern "C" {
            fn _dyld_get_image_header(index: u32) -> *const u8;
        }
        out.push_str(&format!(" (image {:#x})", unsafe { _dyld_get_image_header(0) } as usize));
    }
    for s in top.iter().filter(|s| s.hash != 0 && s.live > 0) {
        // (The frames past the allocator's own.)
        #[cfg(target_os = "macos")]
        let names: Vec<String> = s.frames[..s.n as usize].iter().map(|f| format!("{f:#x}")).collect();
        #[cfg(not(target_os = "macos"))]
        let names: Vec<String> = s.frames[..s.n as usize].iter().map(|&f| crate::exception::host_symbol(f as u64)).filter(|n| !(n.contains("alloc::") || n.contains("GuardedAlloc") || n.contains("heap::") || n.contains("mi_") || n.contains("__rust"))).take(7).collect();
        out.push_str(&format!("\n    {:.1} MiB in {} blocks ({} allocated): {}", s.live as f64 / (1u64 << 20) as f64, s.count, s.allocs, names.join(" < ")));
    }
    let mut g: Vec<(usize, i64)> = BY_GRANULE.iter().enumerate().map(|(i, x)| (i, x.load(Ordering::Relaxed))).filter(|x| x.1 > (1 << 20)).collect();
    g.sort_by_key(|x| std::cmp::Reverse(x.1));
    out.push_str(&format!("
    live by the 64 MiB they start in: {}", g.iter().take(40).map(|(i, b)| if *i == GRANULES - 1 { format!("64 GiB and up {} MiB", b >> 20) } else { format!("{:#x} {} MiB", ((*i as u64) << 26) + HEAP_AT as u64, b >> 20) }).collect::<Vec<_>>().join(", ")));
    out.push_str(&mi_lines());
    crate::info!("{out}");
}

/// The tracked blocks `pick` chooses (called under the lock: no allocation), counted by site, the
/// largest sites with their frames named: the slabs' diagnosis (`recslab::start_diag`).
pub fn held_sites(pick: fn(usize) -> bool) -> String {
    const TOP: usize = 12;
    let mut n = vec![0u32; SITES];
    let mut b = vec![0u64; SITES];
    let mut top = [(0usize, 0u32); TOP];
    let mut sites = [NO_SITE; TOP];
    lock();
    let t = unsafe { &*T.0.get() };
    for e in t.ptrs.iter() {
        if e.0 > GONE && e.2 > 0 && pick(e.0) {
            n[e.2 as usize - 1] += 1;
            b[e.2 as usize - 1] += e.1 as u64;
        }
    }
    for (i, &c) in n.iter().enumerate() {
        if c > top[TOP - 1].1 {
            let mut k = TOP - 1;
            while k > 0 && top[k - 1].1 < c {
                top[k] = top[k - 1];
                k -= 1;
            }
            top[k] = (i, c);
        }
    }
    for k in 0..TOP {
        sites[k] = t.sites[top[k].0];
    }
    unlock();
    let mut out = String::from("; the sites of the blocks in slabs held over 10 s:");
    for k in (0..TOP).filter(|&k| top[k].1 > 0) {
        let s = &sites[k];
        let names: Vec<String> = s.frames[..s.n as usize].iter().map(|&f| crate::exception::host_symbol(f as u64)).filter(|n| !["alloc::", "__rust", "recslab", "heapsites", "impl$0::alloc", "impl$0::realloc", "core::", "smallvec::", "hashbrown::"].iter().any(|k| n.contains(k))).take(6).collect();
        out.push_str(&format!("\n    {} blocks ({} bytes): {}", top[k].1, b[top[k].0], names.join(" < ")));
    }
    out
}

/// Reads `DS_HEAP_SITES` and starts the reporting thread.
pub fn start() {
    let Some(min) = std::env::var("DS_HEAP_SITES").ok().and_then(|v| v.trim().parse::<usize>().ok()).filter(|&n| n > 0) else { return };
    MIN.store(min, Ordering::Relaxed);
    crate::info!("heap sites: tracking live host allocations of at least {min} bytes (DS_HEAP_SITES)");
    let _ = std::thread::Builder::new().name("heap-sites".into()).spawn(|| {
        loop {
            std::thread::sleep(std::time::Duration::from_secs(20));
            report();
        }
    });
}

/// mimalloc's `mi_heap_area_t`.
#[repr(C)]
struct Area {
    blocks: *mut u8,
    reserved: usize,
    committed: usize,
    used: usize,
    block_size: usize,
    full_block_size: usize,
    page: *mut u8,
}

type Visit = unsafe extern "C" fn(*const u8, *const Area, *mut u8, usize, *mut u8) -> bool;
unsafe extern "C" {
    fn mi_heap_visit_blocks(heap: *mut u8, blocks: bool, visit: Visit, arg: *mut u8) -> bool;
}

/// [pages, bytes handed out once, bytes in use] by the blocks' size.
type Areas = std::collections::BTreeMap<usize, [usize; 3]>;

unsafe extern "C" fn area(_: *const u8, a: *const Area, _: *mut u8, _: usize, arg: *mut u8) -> bool {
    let (a, m) = unsafe { (&*a, &mut *(arg as *mut Vec<[usize; 6]>)) };
    if m.len() < m.capacity() {
        m.push([a.full_block_size, 1, a.committed, a.used * a.full_block_size, a.blocks as usize, a.reserved]);
    }
    true
}

/// `DS_HEAP_AREAS=1` (diagnosis): every 20 s mimalloc's pages by the size of their blocks: what they
/// hold against what is in use. Read beside the running threads, so the numbers are near ones.
pub fn start_areas() {
    if std::env::var("DS_HEAP_AREAS").ok().as_deref() != Some("1") {
        return;
    }
    let _ = std::thread::Builder::new().name("heap-areas".into()).spawn(|| {
        // (Room made before the visit: nothing is allocated while the pages are walked.)
        let mut v: Vec<[usize; 6]> = Vec::with_capacity(1 << 18);
        loop {
            std::thread::sleep(std::time::Duration::from_secs(20));
            v.clear();
            unsafe { mi_heap_visit_blocks(std::ptr::null_mut(), false, area, &mut v as *mut _ as *mut u8) };
            let mut m = Areas::new();
            for x in &v {
                let e = m.entry(x[0]).or_default();
                (0..3).for_each(|i| e[i] += x[i + 1]);
            }
            let (held, used) = m.values().fold((0, 0), |s, x| (s.0 + x[1], s.1 + x[2]));
            let mut l: Vec<_> = m.into_iter().collect();
            l.sort_by_key(|(_, x)| std::cmp::Reverse(x[1].saturating_sub(x[2])));
            let mb = |b: usize| b as f64 / (1u64 << 20) as f64;
            crate::info!("heap areas: {} pages hold {:.0} MiB, {:.0} in use; by size (pages, held, in use MiB): {}", v.len(), mb(held), mb(used),
                l.iter().take(40).map(|(s, x)| format!("{s}: {} {:.1} {:.1}", x[0], mb(x[1]), mb(x[2]))).collect::<Vec<_>>().join(", "));
            #[cfg(target_os = "macos")]
            dirty(&mut v);
        }
    });
}

/// The heap's memory that counts (written and not given back), by what lies there: pages of blocks
/// by size, and ranges that belong to none.
#[cfg(target_os = "macos")]
fn dirty(v: &mut [[usize; 6]]) {
    unsafe extern "C" {
        static mach_task_self_: u32;
        fn mach_vm_page_range_query(task: u32, at: u64, size: u64, out: u64, n: *mut u64) -> i32;
    }
    const PAGE: usize = 16 << 10;
    const SPAN: usize = 24 << 30;
    v.sort_by_key(|x| x[4]);
    let mut disp = vec![0i32; 1 << 16];
    let (mut by, mut gaps, mut i) = (Areas::new(), Vec::<[usize; 3]>::new(), 0);
    for part in 0..SPAN / (PAGE << 16) {
        let at = HEAP_AT + part * (PAGE << 16);
        let mut n = disp.len() as u64;
        disp.fill(0);
        if unsafe { mach_vm_page_range_query(mach_task_self_, at as u64, (PAGE << 16) as u64, disp.as_mut_ptr() as u64, &mut n) } != 0 {
            continue;
        }
        for (k, d) in disp.iter().enumerate() {
            // (Dirty or packed away, and not free for the system to take.)
            if d & 0x18 == 0 || d & 0x800 != 0 {
                continue;
            }
            let p = at + k * PAGE;
            while i < v.len() && v[i][4] + v[i][5] <= p {
                i += 1;
            }
            if i < v.len() && v[i][4] < p + PAGE {
                by.entry(v[i][0]).or_default()[1] += PAGE;
            } else if let Some(g) = gaps.last_mut().filter(|g| p - g[0] - g[1] <= PAGE * 4) {
                (g[1], g[2]) = (p + PAGE - g[0], g[2] + PAGE);
            } else {
                gaps.push([p, PAGE, PAGE]);
            }
        }
    }
    let mb = |b: usize| b as f64 / (1u64 << 20) as f64;
    let (a, g) = (by.values().map(|x| x[1]).sum::<usize>(), gaps.iter().map(|x| x[2]).sum::<usize>());
    let mut l: Vec<_> = by.into_iter().collect();
    l.sort_by_key(|(_, x)| std::cmp::Reverse(x[1]));
    let ng = gaps.len();
    gaps.sort_by_key(|x| std::cmp::Reverse(x[2]));
    crate::info!("heap areas: dirty {:.0} MiB in pages of blocks ({}), {:.0} MiB in {ng} ranges of none ({})", mb(a),
        l.iter().take(24).map(|(s, x)| format!("{s}: {:.1}", mb(x[1]))).collect::<Vec<_>>().join(", "), mb(g),
        gaps.iter().take(24).map(|x| format!("{:#x}+{:.1}: {:.1}", x[0], mb(x[1]), mb(x[2]))).collect::<Vec<_>>().join(", "));
}
