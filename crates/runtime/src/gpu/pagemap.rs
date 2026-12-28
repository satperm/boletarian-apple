//! Diagnosis (`DS_PAGE_MAP=<ms>`, macOS): which memory sits in the kernel's compressor and which comes back out of it.
//! A thread asks the kernel about every page of the process each so many ms; pages that were compressed and are now
//! present are told by the allocator of the title's that owns them, or by the kernel's tag of the region. For the long
//! frames of 24 GB Macs, most of which are waits for such pages ("hitch paging", 2026-12-27).
use std::collections::HashMap;

#[repr(C)]
#[derive(Default)]
struct ExtendedInfo {
    protection: i32,
    user_tag: u32,
    pages_resident: u32,
    pages_shared_now_private: u32,
    pages_swapped_out: u32,
    pages_dirtied: u32,
    ref_count: u32,
    shadow_depth: u16,
    external_pager: u8,
    share_mode: u8,
    pages_reusable: u32,
}
const EXTENDED_INFO: i32 = 13;

unsafe extern "C" {
    static mach_task_self_: u32;
    fn mach_vm_region(task: u32, addr: *mut u64, size: *mut u64, flavor: i32, info: *mut ExtendedInfo, count: *mut u32, object: *mut u32) -> i32;
    fn mach_vm_page_range_query(task: u32, addr: u64, size: u64, out: u64, count: *mut u64) -> i32;
}

const PAGE: u64 = 16 << 10;
const CHUNK: u64 = 16 << 20;
const IN: usize = (CHUNK / PAGE) as usize;
/// (VM_PAGE_QUERY_PAGE_PRESENT, .._PAGED_OUT.)
const PRESENT: i32 = 1;
const OUT: i32 = 0x10;

fn every() -> u64 {
    static MS: std::sync::OnceLock<u64> = std::sync::OnceLock::new();
    *MS.get_or_init(|| std::env::var("DS_PAGE_MAP").ok().and_then(|v| v.parse::<u64>().ok()).unwrap_or(0))
}

/// Overwrites of whole pages: [file reads, zeroing] x [pages, compressed ones among them, microseconds of the writes].
static OVER: [[std::sync::atomic::AtomicU64; 3]; 2] = [const { [const { std::sync::atomic::AtomicU64::new(0) }; 3] }; 2];

/// `f` writes all of [a, a + n) (`kind` 0 a file read, 1 zeroing): how many of its pages were in the compressor, brought back
/// only to be written over.
pub fn overwritten<T>(kind: usize, a: u64, n: u64, f: impl FnOnce() -> T) -> T {
    touch(kind, a, n);
    if every() == 0 {
        return f();
    }
    use std::sync::atomic::Ordering::Relaxed;
    let (s, e) = ((a + PAGE - 1) & !(PAGE - 1), (a + n) & !(PAGE - 1));
    let (mut p, mut out, mut d) = (s, 0u64, [0i32; IN]);
    while p < e {
        let x = (p + CHUNK).min(e);
        let mut c = (x - p) / PAGE;
        // SAFETY: `d` holds a chunk's pages.
        if unsafe { mach_vm_page_range_query(mach_task_self_, p, x - p, d.as_mut_ptr() as u64, &mut c) } == 0 {
            out += d[..c as usize].iter().filter(|&&v| v & PRESENT == 0 && v & OUT != 0).count() as u64;
        }
        p = x;
    }
    let t0 = std::time::Instant::now();
    let r = f();
    OVER[kind][0].fetch_add(e.saturating_sub(s) / PAGE, Relaxed);
    OVER[kind][1].fetch_add(out, Relaxed);
    OVER[kind][2].fetch_add(t0.elapsed().as_micros() as u64, Relaxed);
    r
}

/// (`DS_PAGE_WHO=1`, diagnosis:) pages in the compressor of memory of the title's that is about to be touched by us, by what
/// touches it: [file reads, zeroes, textures' first fills, uploads, textures read whole by the checks, all of a texture
/// looked at in points (more than the points touch)].
static WHO: [std::sync::atomic::AtomicU64; 6] = [const { std::sync::atomic::AtomicU64::new(0) }; 6];

pub fn who_on() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var("DS_PAGE_WHO").is_ok_and(|v| v != "0"))
}

/// The pages in the compressor of [a, a + n).
pub fn compressed(a: u64, n: u64) -> u64 {
    let (e, mut p, mut out, mut d) = ((a + n + PAGE - 1) & !(PAGE - 1), a & !(PAGE - 1), 0u64, [0i32; IN]);
    while p < e {
        let x = (p + CHUNK).min(e);
        let mut c = (x - p) / PAGE;
        // SAFETY: `d` holds a chunk's pages.
        if unsafe { mach_vm_page_range_query(mach_task_self_, p, x - p, d.as_mut_ptr() as u64, &mut c) } == 0 {
            out += d[..c as usize].iter().filter(|&&v| v & PRESENT == 0 && v & OUT != 0).count() as u64;
        }
        p = x;
    }
    out
}

pub fn touch(kind: usize, a: u64, n: u64) {
    if who_on() {
        WHO[kind].fetch_add(compressed(a, n), std::sync::atomic::Ordering::Relaxed);
    }
}

/// Compressed pages of heaps that went into the residency set, by the title's allocator: [of blocks the GPU maps, of others].
static HEAPS: [[std::sync::atomic::AtomicU64; 2]; 256] = [const { [const { std::sync::atomic::AtomicU64::new(0) }; 2] }; 256];
extern "C" fn heap_block(g: u64, pages: u32, mapped: u32) {
    HEAPS[crate::engine::owner(g) as usize][(mapped == 0) as usize].fetch_add(pages as u64, std::sync::atomic::Ordering::Relaxed);
}

pub fn heaps_line() -> String {
    let names = crate::engine::names();
    let g = |i: usize, k: usize| HEAPS[i][k].load(std::sync::atomic::Ordering::Relaxed);
    let mut v: Vec<(u64, u64, usize)> = (0..256).map(|i| (g(i, 0), g(i, 1), i)).filter(|x| x.0 + x.1 > 0).collect();
    v.sort_by_key(|x| std::cmp::Reverse(x.0 + x.1));
    unsafe extern "C" {
        // (crates/vkmtl, alias.m.)
        fn vkm_alias_state(g: u64) -> i32;
    }
    // (The title's blocks by allocator: mapped by the GPU, only resident, neither.)
    let mut at = [[0u32; 3]; 256];
    for g in (0x8_0000_0000u64..0x10_0000_0000).step_by(65536) {
        // SAFETY: reads tables that live as long as the process.
        let k = unsafe { vkm_alias_state(g) };
        if k >= 0 {
            at[crate::engine::owner(g) as usize][if k & 4 != 0 { 0 } else if k & 8 != 0 { 1 } else { 2 }] += 1;
        }
    }
    let kinds: Vec<String> = (0..256).filter(|&i| at[i].iter().sum::<u32>() > 64).map(|i| format!("{} {}+{}+{}", names.get(&(i as u8)).map_or("?", |s| s.as_str()), at[i][0] / 16, at[i][1] / 16, at[i][2] / 16)).collect();
    v.iter().take(9).map(|x| format!("{} {}+{}", names.get(&(x.2 as u8)).map_or("?", |s| s.as_str()), x.0, x.1)).collect::<Vec<_>>().join(", ") + "; MiB mapped + only resident + neither: " + &kinds.join(", ")
}

/// So far: `WHO`'s first four, the residency set's [heaps, pages, pages of unmapped blocks], `WHO`'s last two.
pub fn who() -> [u64; 9] {
    unsafe extern "C" {
        // (crates/vkmtl, alias.m.)
        fn vkm_page_who(out: *mut u64);
        static mut vkm_page_who_block: Option<extern "C" fn(u64, u32, u32)>;
    }
    if who_on() {
        // SAFETY: a word written with the same value each time.
        unsafe { vkm_page_who_block = Some(heap_block) };
    }
    let mut m = [0u64; 3];
    // SAFETY: three words are written.
    unsafe { vkm_page_who(m.as_mut_ptr()) };
    let w = |k: usize| WHO[k].load(std::sync::atomic::Ordering::Relaxed);
    [w(0), w(1), w(2), w(3), m[0], m[1], m[2], w(4), w(5)]
}

/// Resident, compressed, come back, gone in, new.
type Sums = [u64; 5];

pub fn start() {
    let ms = every();
    if ms == 0 {
        return;
    }
    let _ = std::thread::Builder::new().name("page-map".into()).spawn(move || run(ms));
}

fn run(ms: u64) {
    let mut was: HashMap<u64, Box<[u8; IN]>> = HashMap::new();
    let mut disp = vec![0i32; IN];
    let (mut names, mut ticks) = (HashMap::<u8, String>::new(), 0u64);
    loop {
        std::thread::sleep(std::time::Duration::from_millis(ms));
        let t0 = std::time::Instant::now();
        if ticks % 40 == 0 {
            names = crate::engine::names();
        }
        ticks += 1;
        let mut by: HashMap<(u8, u32), Sums> = HashMap::new();
        // (Where pages came back: by 16 MiB.)
        let mut at: Vec<(u64, u64)> = Vec::new();
        let mut a = 0u64;
        loop {
            let (mut size, mut info, mut n, mut o) = (0u64, ExtendedInfo::default(), (std::mem::size_of::<ExtendedInfo>() / 4) as u32, 0u32);
            // SAFETY: the kernel writes no more than `n` words of `info`.
            if unsafe { mach_vm_region(mach_task_self_, &mut a, &mut size, EXTENDED_INFO, &mut info, &mut n, &mut o) } != 0 {
                break;
            }
            let end = a + size;
            // (External: files and devices. Nothing in it: not asked about.)
            let empty = info.pages_resident == 0 && info.pages_swapped_out == 0;
            let mut p = a;
            while p < end {
                let e = ((p & !(CHUNK - 1)) + CHUNK).min(end);
                // (The title's memory is shared: its compressed pages are not in the region's counts.)
                if empty && (p..e).step_by(1 << 20).all(|q| crate::engine::owner(q) == 0) {
                    p = e;
                    continue;
                }
                let mut n = (e - p) / PAGE;
                // SAFETY: `disp` holds a chunk's pages.
                let r = unsafe { mach_vm_page_range_query(mach_task_self_, p, e - p, disp.as_mut_ptr() as u64, &mut n) };
                if r == 0 {
                    let w = was.entry(p & !(CHUNK - 1)).or_insert_with(|| Box::new([0; IN]));
                    let first = ((p & (CHUNK - 1)) / PAGE) as usize;
                    let mut back = 0;
                    for (k, &d) in disp[..n as usize].iter().enumerate() {
                        let now = if d & PRESENT != 0 { 1u8 } else if d & OUT != 0 { 2 } else { 0 };
                        let old = std::mem::replace(&mut w[first + k], now);
                        if now == 0 {
                            continue;
                        }
                        let q = p + k as u64 * PAGE;
                        let id = crate::engine::owner(q);
                        let s = by.entry((id, if id == 0 { info.user_tag } else { 0 })).or_default();
                        s[now as usize - 1] += 1;
                        match (old, now) {
                            (2, 1) => {
                                s[2] += 1;
                                back += 1;
                            }
                            (1, 2) => s[3] += 1,
                            (0, 1) => s[4] += 1,
                            _ => {}
                        }
                    }
                    if back > 0 {
                        at.push((back, p & !(CHUNK - 1)));
                    }
                }
                p = e;
            }
            a = end;
        }
        let took = t0.elapsed().as_millis();
        let mut v: Vec<_> = by.into_iter().collect();
        let name = |&(id, tag): &(u8, u32)| if id == 0 { format!("tag {tag}") } else { names.get(&id).cloned().unwrap_or_else(|| format!("allocator {id}")) };
        let back: u64 = v.iter().map(|x| x.1[2]).sum();
        if back >= 1000 {
            v.sort_by_key(|x| std::cmp::Reverse(x.1[2]));
            let l: Vec<String> = v.iter().filter(|x| x.1[2] > 0).take(8).map(|x| format!("{} {}", name(&x.0), x.1[2])).collect();
            at.sort_unstable_by_key(|x| std::cmp::Reverse(x.0));
            let w: Vec<String> = at.iter().take(6).map(|x| format!("{:#x} {}", x.1, x.0)).collect();
            crate::info!("page map: {back} pages back in the last {ms} ms: {}; at {} ({took} ms to look)", l.join(", "), w.join(", "));
        }
        if ticks % 10 == 0 {
            let o = |k: usize, i: usize| OVER[k][i].load(std::sync::atomic::Ordering::Relaxed);
            crate::info!("page map: written over whole so far: file reads {} pages, {} of them compressed, {} ms; zeroing {} pages, {} compressed, {} ms", o(0, 0), o(0, 1), o(0, 2) / 1000, o(1, 0), o(1, 1), o(1, 2) / 1000);
        }
        if ticks % 20 == 0 {
            v.sort_by_key(|x| std::cmp::Reverse(x.1[1]));
            let l: Vec<String> = v.iter().take(14).map(|x| format!("{} {}+{}", name(&x.0), x.1[0] >> 6, x.1[1] >> 6)).collect();
            crate::info!("page map: MiB resident+compressed: {} ({took} ms to look)", l.join(", "));
        }
    }
}
