//! Time, environment, the host module, system and process information, process control, and the
//! calls that only tune Windows (error popups, DPI, power, timer resolution).

use super::{set_last_error, wstr};
use std::ffi::c_void;

// ---------------------------------------------------------------------------------------------
// Time

unsafe extern "C" {
    fn clock_gettime_nsec_np(clock: libc::clockid_t) -> u64;
}

fn now_ns() -> u64 {
    unsafe { clock_gettime_nsec_np(libc::CLOCK_UPTIME_RAW) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn QueryPerformanceCounter(out: *mut i64) -> i32 {
    unsafe { *out = now_ns() as i64 };
    1
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn QueryPerformanceFrequency(out: *mut i64) -> i32 {
    unsafe { *out = 1_000_000_000 };
    1
}

#[unsafe(no_mangle)]
pub extern "C" fn timeBeginPeriod(_ms: u32) -> u32 {
    0
}

#[unsafe(no_mangle)]
pub extern "C" fn timeEndPeriod(_ms: u32) -> u32 {
    0
}

/// Cycle counts as nanoseconds of thread/process CPU time (the port compares them, never reads
/// them as cycles).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn QueryThreadCycleTime(h: *mut c_void, out: *mut u64) -> i32 {
    match super::sync::other_thread_cpu_ns(h as _) {
        // Another thread's (a gone one's handle: a failure).
        Some(ns) => match ns {
            Some(ns) => unsafe { *out = ns },
            None => return 0,
        },
        None => unsafe { *out = clock_gettime_nsec_np(libc::CLOCK_THREAD_CPUTIME_ID) },
    }
    1
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn QueryProcessCycleTime(_h: *mut c_void, out: *mut u64) -> i32 {
    unsafe { *out = clock_gettime_nsec_np(libc::CLOCK_PROCESS_CPUTIME_ID) };
    1
}

/// FILETIME pairs (100 ns): creation, exit, kernel, user.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetProcessTimes(_h: *mut c_void, creation: *mut u64, exit: *mut u64, kernel: *mut u64, user: *mut u64) -> i32 {
    unsafe {
        let mut ru: libc::rusage = std::mem::zeroed();
        libc::getrusage(libc::RUSAGE_SELF, &mut ru);
        let t = |tv: libc::timeval| (tv.tv_sec as u64 * 10_000_000) + tv.tv_usec as u64 * 10;
        *creation = 0;
        *exit = 0;
        *kernel = t(ru.ru_stime);
        *user = t(ru.ru_utime);
    }
    1
}

// ---------------------------------------------------------------------------------------------
// Environment

/// Allocates nothing: the port reads its switches from the global allocator's first call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetEnvironmentVariableW(name: *const u16, buf: *mut u16, size: u32) -> u32 {
    if name.is_null() {
        return 0;
    }
    // The name as UTF-8 on the stack.
    let mut n = [0u8; 512];
    let mut len = 0usize;
    let mut i = 0usize;
    unsafe {
        while *name.add(i) != 0 {
            i += 1;
        }
        for c in char::decode_utf16(std::slice::from_raw_parts(name, i).iter().copied()) {
            let c = c.unwrap_or('?');
            if len + 4 >= n.len() {
                return 0;
            }
            len += c.encode_utf8(&mut n[len..]).len();
        }
        let v = libc::getenv(n.as_ptr() as *const libc::c_char);
        if v.is_null() {
            set_last_error(super::ERROR_ENVVAR_NOT_FOUND);
            return 0;
        }
        let bytes = std::ffi::CStr::from_ptr(v).to_bytes();
        let text = std::str::from_utf8(bytes).unwrap_or("");
        let need = text.encode_utf16().count();
        if need + 1 > size as usize {
            return (need + 1) as u32;
        }
        for (k, u) in text.encode_utf16().enumerate() {
            *buf.add(k) = u;
        }
        *buf.add(need) = 0;
        need as u32
    }
}

// ---------------------------------------------------------------------------------------------
// The host module

/// This executable's Mach header (the module handle of `GetModuleHandleW(NULL)`).
fn main_image() -> *mut c_void {
    unsafe extern "C" {
        fn _dyld_get_image_header(i: u32) -> *const c_void;
    }
    unsafe { _dyld_get_image_header(0) as *mut c_void }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetModuleHandleW(name: *const u16) -> *mut c_void {
    if name.is_null() {
        return main_image();
    }
    set_last_error(super::ERROR_FILE_NOT_FOUND);
    std::ptr::null_mut()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetModuleHandleA(name: *const u8) -> *mut c_void {
    if name.is_null() {
        return main_image();
    }
    set_last_error(super::ERROR_FILE_NOT_FOUND);
    std::ptr::null_mut()
}

/// `GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS` (4): the image holding the address (dladdr).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetModuleHandleExW(flags: u32, name: *const u16, out: *mut *mut c_void) -> i32 {
    unsafe {
        if flags & 4 != 0 {
            let mut info: libc::Dl_info = std::mem::zeroed();
            if libc::dladdr(name as *const c_void, &mut info) != 0 && !info.dli_fbase.is_null() {
                *out = info.dli_fbase;
                return 1;
            }
            *out = std::ptr::null_mut();
            return 0;
        }
        *out = GetModuleHandleW(name);
        (!(*out).is_null()) as i32
    }
}

/// The executable's path for its handle (or NULL); other images by their Mach header (dladdr).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetModuleFileNameW(h: *mut c_void, buf: *mut u16, size: u32) -> u32 {
    let path = if h.is_null() || h == main_image() {
        std::env::current_exe().ok().map(|p| p.to_string_lossy().into_owned())
    } else {
        unsafe {
            let mut info: libc::Dl_info = std::mem::zeroed();
            (libc::dladdr(h, &mut info) != 0 && !info.dli_fname.is_null()).then(|| std::ffi::CStr::from_ptr(info.dli_fname).to_string_lossy().into_owned())
        }
    };
    let Some(p) = path else {
        return 0;
    };
    let w: Vec<u16> = p.encode_utf16().collect();
    let n = w.len().min(size.saturating_sub(1) as usize);
    unsafe {
        std::ptr::copy_nonoverlapping(w.as_ptr(), buf, n);
        *buf.add(n) = 0;
    }
    n as u32
}

/// Windows DLLs do not exist here: loading one fails (the port's optional libraries: upscalers,
/// Streamline, XInput fall back).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn LoadLibraryW(_name: *const u16) -> *mut c_void {
    set_last_error(126); // ERROR_MOD_NOT_FOUND
    std::ptr::null_mut()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn LoadLibraryExW(_name: *const u16, _file: *mut c_void, _flags: u32) -> *mut c_void {
    set_last_error(126);
    std::ptr::null_mut()
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetProcAddress(_h: *mut c_void, _name: *const u8) -> *mut c_void {
    set_last_error(127); // ERROR_PROC_NOT_FOUND
    std::ptr::null_mut()
}

// ---------------------------------------------------------------------------------------------
// System and process information

/// `MEMORYSTATUSEX` (dwLength first).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn GlobalMemoryStatusEx(m: *mut u64) -> i32 {
    unsafe {
        let mut total = 0u64;
        let mut len = 8usize;
        libc::sysctlbyname(c"hw.memsize".as_ptr(), &mut total as *mut u64 as *mut c_void, &mut len, std::ptr::null_mut(), 0);
        let avail = total.saturating_sub(footprint());
        let p = m as *mut u32;
        *p.add(1) = (100 - avail * 100 / total.max(1)) as u32; // dwMemoryLoad
        let q = m;
        *q.add(1) = total; // ullTotalPhys
        *q.add(2) = avail; // ullAvailPhys
        *q.add(3) = total * 2; // ullTotalPageFile
        *q.add(4) = avail + total; // ullAvailPageFile
        *q.add(5) = 0x7FFF_FFFF_0000; // ullTotalVirtual
        *q.add(6) = 0x7000_0000_0000; // ullAvailVirtual
        *q.add(7) = 0;
    }
    1
}

/// The process's physical footprint (what Activity Monitor shows as memory).
pub fn footprint() -> u64 {
    #[repr(C)]
    struct VmInfo {
        virtual_size: u64,
        region_count: i32,
        page_size: i32,
        resident_size: u64,
        resident_size_peak: u64,
        device: u64,
        device_peak: u64,
        internal: u64,
        internal_peak: u64,
        external: u64,
        external_peak: u64,
        reusable: u64,
        reusable_peak: u64,
        purgeable_volatile_pmap: u64,
        purgeable_volatile_resident: u64,
        purgeable_volatile_virtual: u64,
        compressed: u64,
        compressed_peak: u64,
        compressed_lifetime: u64,
        phys_footprint: u64,
        rest: [u64; 32],
    }
    unsafe extern "C" {
        static mach_task_self_: u32;
        fn task_info(task: u32, flavor: u32, info: *mut i32, count: *mut u32) -> i32;
    }
    let mut v: VmInfo = unsafe { std::mem::zeroed() };
    let mut count = (std::mem::size_of::<VmInfo>() / 4) as u32;
    // TASK_VM_INFO = 22
    if unsafe { task_info(mach_task_self_, 22, &mut v as *mut VmInfo as *mut i32, &mut count) } != 0 {
        return 0;
    }
    v.phys_footprint
}

/// `PROCESS_MEMORY_COUNTERS(_EX)`: the working set and private bytes as the footprint.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetProcessMemoryInfo(_h: *mut c_void, c: *mut u8, cb: u32) -> i32 {
    let f = footprint() as usize;
    unsafe {
        std::ptr::write_bytes(c, 0, cb as usize);
        *(c as *mut u32) = cb;
        let u = c.add(8) as *mut usize; // PageFaultCount (u32) + pad, then sizes
        *u.add(0) = f; // PeakWorkingSetSize
        *u.add(1) = f; // WorkingSetSize
        *u.add(4) = 0; // QuotaPeakNonPagedPoolUsage...
        *u.add(6) = f; // PagefileUsage
        *u.add(7) = f; // PeakPagefileUsage
        if cb >= 80 {
            *u.add(8) = f; // PrivateUsage
        }
    }
    1
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetSystemMetrics(index: i32) -> i32 {
    // SM_CXSCREEN 0, SM_CYSCREEN 1: the main display's size in points.
    match index {
        0 => 1920,
        1 => 1080,
        _ => 0,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetLogicalProcessorInformationEx(_rel: i32, _buf: *mut c_void, len: *mut u32) -> i32 {
    unsafe { *len = 0 };
    set_last_error(super::ERROR_NOT_SUPPORTED);
    0
}

#[unsafe(no_mangle)]
pub extern "C" fn IsDebuggerPresent() -> i32 {
    0
}

// ---------------------------------------------------------------------------------------------
// Process control

#[unsafe(no_mangle)]
pub unsafe extern "C" fn TerminateProcess(h: *mut c_void, code: u32) -> i32 {
    if h as isize == -1 {
        unsafe { libc::_exit(code as i32) };
    }
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetExitCodeProcess(_h: *mut c_void, code: *mut u32) -> i32 {
    unsafe { *code = 259 };
    1
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn DebugBreak() {
    unsafe { libc::raise(libc::SIGTRAP) };
}

// ---------------------------------------------------------------------------------------------
// Windows-only tuning: accepted, nothing to do

#[unsafe(no_mangle)]
pub extern "C" fn SetErrorMode(_mode: u32) -> u32 {
    0
}

#[unsafe(no_mangle)]
pub extern "C" fn SetProcessDpiAwarenessContext(_ctx: isize) -> i32 {
    1
}

#[unsafe(no_mangle)]
pub extern "C" fn SetThreadDpiAwarenessContext(ctx: isize) -> isize {
    ctx
}

#[unsafe(no_mangle)]
pub extern "C" fn SetThreadExecutionState(_flags: u32) -> u32 {
    0x8000_0000
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn SetProcessInformation(_h: *mut c_void, _class: i32, _info: *const c_void, _size: u32) -> i32 {
    1
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn SetProcessWorkingSetSizeEx(_h: *mut c_void, _min: usize, _max: usize, _flags: u32) -> i32 {
    1
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn LocalFree(_p: *mut c_void) -> *mut c_void {
    std::ptr::null_mut()
}

/// A message box: printed on stderr (no window: the port's errors also go to its log).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn MessageBoxW(_hwnd: *mut c_void, text: *const u16, caption: *const u16, _kind: u32) -> i32 {
    let t = unsafe { wstr(text) }.unwrap_or_default();
    let c = unsafe { wstr(caption) }.unwrap_or_default();
    eprintln!("[{c}] {t}");
    1 // IDOK
}

// ---------------------------------------------------------------------------------------------
// Modules (dyld's images; handles are Mach headers)

unsafe extern "C" {
    fn _dyld_image_count() -> u32;
    fn _dyld_get_image_header(i: u32) -> *const c_void;
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn EnumProcessModules(_h: *mut c_void, mods: *mut *mut c_void, cb: u32, needed: *mut u32) -> i32 {
    unsafe {
        let n = _dyld_image_count();
        let room = cb as usize / 8;
        for i in 0..(n as usize).min(room) {
            *mods.add(i) = _dyld_get_image_header(i as u32) as *mut c_void;
        }
        *needed = n * 8;
    }
    1
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn K32EnumProcessModules(h: *mut c_void, mods: *mut *mut c_void, cb: u32, needed: *mut u32) -> i32 {
    unsafe { EnumProcessModules(h, mods, cb, needed) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn K32GetModuleFileNameExW(_p: *mut c_void, h: *mut c_void, buf: *mut u16, size: u32) -> u32 {
    unsafe { GetModuleFileNameW(h, buf, size) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn K32GetMappedFileNameW(_p: *mut c_void, _a: *const c_void, _buf: *mut u16, _size: u32) -> u32 {
    0
}

/// No Windows folder here.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetSystemWindowsDirectoryW(_buf: *mut u16, _size: u32) -> u32 {
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetSystemDirectoryW(_buf: *mut u16, _size: u32) -> u32 {
    0
}
