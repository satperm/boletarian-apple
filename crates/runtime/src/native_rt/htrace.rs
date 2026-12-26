//! Where every thread was in a hitch (macOS, `DS_HITCH_STACKS=<file>`): a sampler looks at the
//! process's threads every 2 ms, keeps the last 2 s, and writes the samples of each hitch
//! (`gpu::hitch::flip`), and of one ordinary frame in 300 to compare with (of each frame in 40 where
//! the looks are closer than 1 ms, `DS_HITCH_STACKS_US`), into the file: raw
//! addresses, named afterwards from the images' bases it writes first (`atos`).
//!
//! A thread that used no CPU since its last sample is where it was: only threads that ran are
//! stopped and walked (their frame pointers, inside their own stacks).

use std::collections::{HashMap, VecDeque};
use std::io::Write;
use std::sync::atomic::{AtomicBool, Ordering};

const DEPTH: usize = 24;
const KEEP_US: u64 = 2_000_000;
type Stack = [u64; DEPTH];

static ON: AtomicBool = AtomicBool::new(false);
/// Frames to write: flip, from, to, the median, a hitch or not.
static ASKED: parking_lot::Mutex<Vec<(u64, u64, u64, u64, bool)>> = parking_lot::Mutex::new(Vec::new());

/// `DS_HITCH_STACKS_US=<us>` (2000): the time between two looks.
fn step() -> u64 {
    static N: std::sync::OnceLock<u64> = std::sync::OnceLock::new();
    *N.get_or_init(|| std::env::var("DS_HITCH_STACKS_US").ok().and_then(|v| v.parse().ok()).unwrap_or(2000).max(100))
}

/// A presented frame [a, b] (`gpu::hitch::now_us`).
pub fn flip(n: u64, a: u64, b: u64, median: u64, hitch: bool) {
    if ON.load(Ordering::Relaxed) && (hitch || n % if !only().is_empty() { 7 } else if step() < 1000 { 40 } else { 300 } == 0) && b - a < 1_000_000 {
        ASKED.lock().push((n, a, b, median, hitch));
    }
}

/// What else is noted between the looks (`note`): the time and the text.
static NOTES: parking_lot::Mutex<VecDeque<(u64, String)>> = parking_lot::Mutex::new(VecDeque::new());

/// An event of the frame (a hand-over, work the GPU has passed) for the file's `M` lines, with the
/// caller's frames (raw return addresses) where `stack`.
pub fn note(stack: bool, what: impl FnOnce() -> String) {
    if !ON.load(Ordering::Relaxed) {
        return;
    }
    let mut t = what();
    if stack {
        let mut fp: u64;
        unsafe { std::arch::asm!("mov {}, x29", out(reg) fp) };
        let mut name = [0u8; 64];
        unsafe { libc::pthread_getname_np(libc::pthread_self(), name.as_mut_ptr().cast(), 64) };
        t.push_str(&format!(" by:{}", String::from_utf8_lossy(&name[..name.iter().position(|b| *b == 0).unwrap_or(64)]).replace(' ', "_")));
        for _ in 0..28 {
            let [next, lr] = unsafe { *(fp as *const [u64; 2]) };
            t.push_str(&format!(" {:x}", lr & 0x7f_ffff_ffff));
            if next <= fp || next - fp > 1 << 20 {
                break;
            }
            fp = next;
        }
    }
    let now = crate::gpu::hitch::now_us();
    let mut g = NOTES.lock();
    g.push_back((now, t));
    while g.front().is_some_and(|x| x.0 + KEEP_US < now) {
        g.pop_front();
    }
}

/// `DS_HITCH_STACKS_OF=<name parts, with commas>`: only these threads are looked at, the looks closer.
fn only() -> &'static [String] {
    static V: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();
    V.get_or_init(|| std::env::var("DS_HITCH_STACKS_OF").map(|v| v.split(',').filter(|x| !x.is_empty()).map(String::from).collect()).unwrap_or_default())
}

#[repr(C)]
#[derive(Default)]
struct BasicInfo {
    user: [i32; 2],
    system: [i32; 2],
    usage: i32,
    policy: i32,
    run_state: i32,
    flags: i32,
    suspended: i32,
    sleep: i32,
}

/// `arm_thread_state64_t`: x0-x28, fp, lr, sp, pc, cpsr, flags.
#[repr(C)]
struct Regs {
    x: [u64; 29],
    fp: u64,
    lr: u64,
    sp: u64,
    pc: u64,
    cpsr: u32,
    flags: u32,
}

unsafe extern "C" {
    static mach_task_self_: u32;
    fn task_threads(task: u32, list: *mut *mut u32, n: *mut u32) -> i32;
    fn thread_info(t: u32, flavor: u32, out: *mut i32, n: *mut u32) -> i32;
    fn thread_get_state(t: u32, flavor: i32, out: *mut u32, n: *mut u32) -> i32;
    fn thread_suspend(t: u32) -> i32;
    fn thread_resume(t: u32) -> i32;
    fn mach_thread_self() -> u32;
    fn mach_port_deallocate(task: u32, port: u32) -> i32;
    fn mach_vm_deallocate(task: u32, a: u64, n: u64) -> i32;
    fn pthread_from_mach_thread_np(t: u32) -> libc::pthread_t;
    fn _dyld_image_count() -> u32;
    fn _dyld_get_image_header(i: u32) -> *const std::ffi::c_void;
    fn _dyld_get_image_name(i: u32) -> *const std::ffi::c_char;
}

struct Thread {
    port: u32,
    name: String,
    /// Its stack [lo, hi).
    stack: (u64, u64),
    cpu: u64,
    last: u32,
}

/// The process's threads, their names and stacks.
fn threads(old: &mut Vec<Thread>, me: u32) {
    let (mut list, mut n) = (std::ptr::null_mut::<u32>(), 0u32);
    if unsafe { task_threads(mach_task_self_, &mut list, &mut n) } != 0 {
        return;
    }
    let ports: Vec<u32> = unsafe { std::slice::from_raw_parts(list, n as usize) }.to_vec();
    unsafe { mach_vm_deallocate(mach_task_self_, list as u64, n as u64 * 4) };
    old.retain(|t| ports.contains(&t.port));
    for p in ports {
        if p == me || old.iter().any(|t| t.port == p) {
            // (A right taken for each listing: given back.)
            unsafe { mach_port_deallocate(mach_task_self_, p) };
            continue;
        }
        let pt = unsafe { pthread_from_mach_thread_np(p) };
        if pt == 0 {
            continue;
        }
        let mut b = [0i8; 64];
        unsafe { libc::pthread_getname_np(pt, b.as_mut_ptr(), b.len()) };
        let mut name = unsafe { std::ffi::CStr::from_ptr(b.as_ptr()) }.to_string_lossy().replace('\t', " ");
        if name.is_empty() {
            // (The title's threads: named in their own table only. Asked again while it is taken.)
            let Some(g) = crate::thread::THREADS.try_lock() else { continue };
            name = g.iter().find(|g| g.host_tid.load(Ordering::Relaxed) as u32 == p).map_or_else(|| format!("thread {p:#x}"), |g| g.name());
        }
        let (hi, len) = unsafe { (libc::pthread_get_stackaddr_np(pt) as u64, libc::pthread_get_stacksize_np(pt) as u64) };
        old.push(Thread { port: p, name, stack: (hi - len, hi), cpu: u64::MAX, last: 0 });
    }
}

/// The thread's return addresses, innermost first. Allocates nothing while it is stopped.
fn walk(t: &Thread) -> Stack {
    let mut out = [0u64; DEPTH];
    unsafe {
        if thread_suspend(t.port) != 0 {
            return out;
        }
        let mut r: Regs = std::mem::zeroed();
        let mut n = (std::mem::size_of::<Regs>() / 4) as u32;
        if thread_get_state(t.port, 6, &mut r as *mut _ as *mut u32, &mut n) == 0 {
            const A: u64 = (1 << 47) - 1;
            out[0] = r.pc & A;
            out[1] = r.lr & A;
            let mut fp = r.fp;
            for o in out.iter_mut().skip(2) {
                if fp < t.stack.0 || fp + 16 > t.stack.1 || fp & 7 != 0 {
                    break;
                }
                let f = fp as *const u64;
                *o = *f.add(1) & A;
                let next = *f;
                if next <= fp {
                    break;
                }
                fp = next;
            }
        }
        thread_resume(t.port);
    }
    out
}

/// Starts the sampler if `DS_HITCH_STACKS` names a file.
pub fn start() {
    let Ok(path) = std::env::var("DS_HITCH_STACKS") else { return };
    let Ok(file) = std::fs::File::create(&path) else {
        crate::warn!("hitch stacks: {path} cannot be made");
        return;
    };
    ON.store(true, Ordering::Relaxed);
    let _ = std::thread::Builder::new().name("hitch-stacks".into()).spawn(move || sampler(file));
    crate::info!("hitch stacks: every thread each 2 ms, the hitches' into {path}");
}

fn sampler(file: std::fs::File) {
    let mut f = std::io::BufWriter::new(file);
    let me = unsafe { mach_thread_self() };
    let mut ts: Vec<Thread> = Vec::new();
    let mut stacks: Vec<Stack> = vec![[0; DEPTH]];
    let mut index: HashMap<Stack, u32> = HashMap::new();
    let mut names: Vec<String> = Vec::new();
    // (time, [(name, ran, stack)])
    let mut ring: VecDeque<(u64, Vec<(u32, bool, u32)>)> = VecDeque::new();
    let mut looked: Option<std::time::Instant> = None;
    let mut images = 0;
    loop {
        std::thread::sleep(std::time::Duration::from_micros(step()));
        if looked.is_none_or(|t| t.elapsed().as_millis() > 1000) {
            looked = Some(std::time::Instant::now());
            threads(&mut ts, me);
            if !only().is_empty() {
                ts.retain(|t| only().iter().any(|x| t.name.contains(x.as_str())));
            }
            let n = unsafe { _dyld_image_count() };
            for i in images..n {
                let (h, p) = unsafe { (_dyld_get_image_header(i) as u64, _dyld_get_image_name(i)) };
                if !p.is_null() {
                    let _ = writeln!(f, "I\t{h:#x}\t{}", unsafe { std::ffi::CStr::from_ptr(p) }.to_string_lossy());
                }
            }
            images = n;
        }
        let now = crate::gpu::hitch::now_us();
        let mut row = Vec::with_capacity(ts.len());
        for t in ts.iter_mut() {
            let mut b = BasicInfo::default();
            let mut n = 10u32;
            if unsafe { thread_info(t.port, 3, &mut b as *mut _ as *mut i32, &mut n) } != 0 {
                continue;
            }
            let cpu = (b.user[0] + b.system[0]) as u64 * 1_000_000 + (b.user[1] + b.system[1]) as u64;
            // (1: running or ready.)
            let ran = b.run_state == 1;
            if cpu != t.cpu || ran {
                t.cpu = cpu;
                let s = walk(t);
                t.last = *index.entry(s).or_insert_with(|| {
                    stacks.push(s);
                    stacks.len() as u32 - 1
                });
            }
            let k = match names.iter().position(|x| *x == t.name) {
                Some(k) => k,
                None => {
                    names.push(t.name.clone());
                    names.len() - 1
                }
            };
            row.push((k as u32, ran, t.last));
        }
        ring.push_back((now, row));
        while ring.front().is_some_and(|x| x.0 + KEEP_US < now) {
            ring.pop_front();
        }
        for (n, a, b, median, hitch) in std::mem::take(&mut *ASKED.lock()) {
            let _ = writeln!(f, "{}\t{n}\t{a}\t{b}\t{median}", if hitch { "H" } else { "F" });
            for (t, m) in NOTES.lock().iter().filter(|x| x.0 + median > a && x.0 <= b) {
                let _ = writeln!(f, "M\t{}\t{m}", *t as i64 - a as i64);
            }
            for (t, row) in ring.iter().filter(|x| x.0 + median > a && x.0 <= b) {
                let _ = write!(f, "S\t{}", *t as i64 - a as i64);
                for (k, ran, s) in row {
                    let _ = write!(f, "\t{}{}:", if *ran { "+" } else { "-" }, names[*k as usize]);
                    for x in stacks[*s as usize].iter().take_while(|x| **x != 0) {
                        let _ = write!(f, "{x:x},");
                    }
                }
                let _ = writeln!(f);
            }
            let _ = f.flush();
        }
    }
}
