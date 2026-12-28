//! The native arm64 process (the macOS notes, F4): the game's x86-64 modules run as arm64 code
//! lifted from them ahead of time (static recompilation, as the ISS port does), in a library made
//! on the player's Mac from their own game files: `liblifted.dylib` (`DS_LIFTED` names it; the
//! default is beside the program). The library brings its own glue (the dispatch of guest calls,
//! the calls of host functions with the guest's System V arguments, a call of the host into the
//! game's bytes turned into a call of their lifted function); this module loads it and hands it the
//! runtime's side (`DsHost`), getting its entry points back (`DsLifted`). Nothing of the game is in
//! this program.

use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::sync::OnceLock;

/// The lifted code's register context (`Ctx` of the lifter's lifted.h): 16 GPRs, 16 ymm, fs base.
pub const CTX_BYTES: usize = 16 * 8 + 16 * 32 + 8;
/// The fs base in the context.
pub const CTX_FS: usize = 16 * 8 + 16 * 32;
const CTX_RSP: usize = 0x20;
const ABI: u32 = 3;

#[repr(C)]
struct DsHost {
    version: u32,
    image_base: u64,
    image_size: u64,
    stub_index: extern "C" fn(u64) -> i64,
    unresolved_call: extern "C" fn(u64, *const u64, u64) -> u64,
    fatal: extern "C" fn(*const c_char),
    log: extern "C" fn(*const c_char),
    /// A title fix's hook (`titlefix::native_hook`): the lifted context, the fix's index.
    hook: extern "C" fn(*mut u64, u32),
}

#[repr(C)]
#[derive(Clone, Copy)]
struct DsLifted {
    version: u32,
    guest_call: unsafe extern "C" fn(u64, u64, u64, u64, u64, u64, u64) -> u64,
    thread_call: unsafe extern "C" fn(u64, u64, u64, *mut u64) -> u64,
    thread_exit: unsafe extern "C" fn(u64, u64) -> !,
    presignal: unsafe extern "C" fn(c_int, *mut libc::siginfo_t, *mut c_void) -> c_int,
    set_fs: unsafe extern "C" fn(u64),
    get_fs: unsafe extern "C" fn() -> u64,
    stack_init: unsafe extern "C" fn(u64),
    ctx: unsafe extern "C" fn() -> *mut c_void,
    stats: unsafe extern "C" fn(*mut c_char, usize),
    ctx_alloc: unsafe extern "C" fn() -> *mut c_void,
    set_ctx: unsafe extern "C" fn(*mut c_void),
}

static L: OnceLock<DsLifted> = OnceLock::new();

fn l() -> &'static DsLifted {
    L.get().unwrap_or_else(|| fatal("the lifted game is not loaded yet"))
}

extern "C" fn host_stub_index(addr: u64) -> i64 {
    crate::loader::stub_index(addr)
}

extern "C" fn host_unresolved_call(index: u64, args: *const u64, ret: u64) -> u64 {
    crate::hle::unresolved_handler(index, args, ret)
}

extern "C" fn host_fatal(what: *const c_char) {
    let s = unsafe { CStr::from_ptr(what) }.to_string_lossy().into_owned();
    let at = state();
    crate::error!("lifted: {at}");
    // (The end of a game being played, as a fault's: a report beside the log, the player told, the GPU's work ended. Before
    // 2026-12-28 the process was just gone: the title's own stop, "Out of Memory, Requesting ...", left no report.
    // `DS_STOP_REPORT=0`: as then.)
    if std::env::var("DS_STOP_REPORT").is_ok_and(|v| v.trim() == "0") {
        fatal(&s)
    }
    let said = crate::hle::kernel::fs::last_said();
    crate::fatal_report(&format!("FATAL the title stopped itself, or its code cannot go on: {s}\n  the title's last message:\n{said}  the thread: {at}\n"));
    crate::fatal_exit(30, "the title stopped")
}

/// `DS_TEST_FAULT=3` with a script's `print "dsport-test: stop"`: the title's own stop, for a look at its report.
pub fn test_stop() {
    if std::env::var("DS_TEST_FAULT").is_ok_and(|v| v == "3") {
        host_fatal(c"lifted: a test stop".as_ptr());
    }
}

/// Whether the bytes before `v` (inside the image) can be a call's.
fn behind_call(v: u64) -> bool {
    // SAFETY: the image stays mapped and readable.
    let b = |k: u64| unsafe { std::ptr::read_volatile((v - k) as *const u8) };
    b(5) == 0xe8 || [2, 3, 4, 6, 7].iter().any(|&k| b(k) == 0xff)
}

/// The calling thread's guest registers and the return addresses on its guest stack (words that point behind a call in the
/// title's code, innermost first; some may be left from calls already over), for the end of a game: a check of the title's
/// own that failed names only itself.
fn state() -> String {
    const NAMES: [&str; 16] = ["rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15"];
    let Some(l) = L.get() else { return "no context".into() };
    let c = unsafe { (l.ctx)() } as *const u64;
    if c.is_null() {
        return "no context".into();
    }
    // SAFETY: the context begins with the sixteen registers in this order (the lifter's `Ctx`).
    let r: [u64; 16] = std::array::from_fn(|i| unsafe { std::ptr::read_volatile(c.add(i)) });
    let mut s: String = NAMES.iter().zip(&r).map(|(n, v)| format!("{n} {v:#x} ")).collect();
    s += "stack:";
    let (mut a, mut n) = (r[4] & !7, 0);
    for _ in 0..4096 {
        if n == 40 || !crate::mem::readable(a, 8) {
            break;
        }
        let v = unsafe { std::ptr::read_volatile(a as *const u64) };
        if let Some(o) = crate::loader::module_at(v).map(|m| v - m.base).filter(|&o| o > 8)
            && behind_call(v)
        {
            s += &format!(" {o:#x}");
            n += 1;
        }
        a += 8;
    }
    s
}

extern "C" fn host_log(what: *const c_char) {
    let s = unsafe { CStr::from_ptr(what) }.to_string_lossy().into_owned();
    crate::info!("{s}");
}

/// Logs `what` and ends the process.
pub fn fatal(what: &str) -> ! {
    crate::error!("lifted: {what}");
    crate::log::flush();
    std::process::exit(30)
}

/// Where the lifted library is: `DS_LIFTED`, else beside the program (the app's Resources
/// folder for a bundle).
fn library_path() -> std::path::PathBuf {
    if let Some(p) = std::env::var_os("DS_LIFTED") {
        return p.into();
    }
    let exe = std::env::current_exe().unwrap_or_default();
    let dir = exe.parent().map(|p| p.to_path_buf()).unwrap_or_default();
    let res = dir.join("../Resources/liblifted.dylib");
    if res.exists() { res } else { dir.join("liblifted.dylib") }
}

/// Loads the lifted modules for the guest image [base, base + size); before any guest code runs.
pub fn init(base: u64, size: u64) {
    let path = library_path();
    let c = CString::new(path.to_string_lossy().as_bytes()).unwrap();
    let t = std::time::Instant::now();
    let h = unsafe { libc::dlopen(c.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL) };
    if h.is_null() {
        let e = unsafe { CStr::from_ptr(libc::dlerror()) }.to_string_lossy().into_owned();
        fatal(&format!("cannot load {}: {e}", path.display()));
    }
    let f = unsafe { libc::dlsym(h, c"ds_lifted_init".as_ptr()) };
    if f.is_null() {
        fatal(&format!("{} has no ds_lifted_init", path.display()));
    }
    let init: extern "C" fn(*const DsHost, *mut DsLifted) -> c_int = unsafe { std::mem::transmute(f) };
    let host = DsHost {
        version: ABI,
        image_base: base,
        image_size: size,
        stub_index: host_stub_index,
        unresolved_call: host_unresolved_call,
        fatal: host_fatal,
        log: host_log,
        hook: crate::titlefix::native_hook,
    };
    let mut out = std::mem::MaybeUninit::<DsLifted>::zeroed();
    let n = init(&host, out.as_mut_ptr());
    if n < 0 {
        fatal(&format!("{}: another interface version", path.display()));
    }
    let out = unsafe { out.assume_init() };
    let _ = L.set(out);
    winshim::win32::veh::PRE_SIGNAL.store(out.presignal as usize, std::sync::atomic::Ordering::Release);
    crate::info!("lifted: {} loaded in {:.0} ms ({n} functions)", path.display(), t.elapsed().as_secs_f64() * 1e3);
}

pub fn loaded() -> bool {
    L.get().is_some()
}

/// Calls guest function `target` with up to six integer arguments on this thread.
pub fn guest_call(target: u64, a: &[u64]) -> u64 {
    let g = |i: usize| a.get(i).copied().unwrap_or(0);
    unsafe { (l().guest_call)(target, g(0), g(1), g(2), g(3), g(4), g(5)) }
}

pub unsafe fn thread_call(entry: u64, a0: u64, a1: u64, saved: *mut u64) -> u64 {
    unsafe { (l().thread_call)(entry, a0, a1, saved) }
}

pub unsafe fn thread_exit(saved: u64, value: u64) -> ! {
    unsafe { (l().thread_exit)(saved, value) }
}

pub fn set_fs(tp: u64) {
    if let Some(l) = L.get() {
        unsafe { (l.set_fs)(tp) }
    }
}

pub fn stack_init(bytes: u64) {
    if let Some(l) = L.get() {
        unsafe { (l.stack_init)(bytes) }
    }
}

/// This thread's lifted context (`CTX_BYTES`).
pub fn ctx() -> *mut u8 {
    unsafe { (l().ctx)() as *mut u8 }
}

/// A context of its own for a fiber: lifted code carries its context down its whole call chain,
/// so a fiber resumed on another thread must bring its own (a thread's would be another fiber's).
pub fn ctx_alloc() -> *mut u8 {
    unsafe { (l().ctx_alloc)() as *mut u8 }
}

/// This thread runs `c` from now on (a fiber started or resumed here); its fs base is the thread's.
pub fn set_ctx(c: *mut u8) {
    unsafe { (l().set_ctx)(c as *mut c_void) }
}

/// Sets this thread's guest stack pointer.
pub fn set_rsp(v: u64) {
    unsafe { std::ptr::write_unaligned(ctx().add(CTX_RSP) as *mut u64, v) }
}

pub fn stats() -> String {
    let Some(l) = L.get() else { return String::new() };
    let mut b = [0 as c_char; 256];
    unsafe { (l.stats)(b.as_mut_ptr(), b.len()) };
    unsafe { CStr::from_ptr(b.as_ptr()) }.to_string_lossy().into_owned()
}
