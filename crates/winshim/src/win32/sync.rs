//! Events, mutexes, waitable timers, threads and the waits on them; WaitOnAddress.

use super::handles::{self, Handle, Obj, PSEUDO_PROCESS, PSEUDO_THREAD, TABLE};
use super::{set_last_error, wstr};
use std::ffi::c_void;
use std::sync::Arc;
use std::time::{Duration, Instant};

const WAIT_OBJECT_0: u32 = 0;
const WAIT_TIMEOUT: u32 = 258;
const WAIT_FAILED: u32 = u32::MAX;
const INFINITE: u32 = u32::MAX;
const STILL_ACTIVE: u32 = 259;
const CREATE_SUSPENDED: u32 = 4;

/// This thread's id as the port uses it (`GetCurrentThreadId`, `OpenThread`): its Mach port.
pub fn tid() -> u32 {
    unsafe { libc::pthread_mach_thread_np(libc::pthread_self()) }
}

#[unsafe(no_mangle)]
pub extern "C" fn GetCurrentThreadId() -> u32 {
    tid()
}

#[unsafe(no_mangle)]
pub extern "C" fn GetCurrentProcessId() -> u32 {
    std::process::id()
}

#[unsafe(no_mangle)]
pub extern "C" fn GetCurrentProcess() -> Handle {
    PSEUDO_PROCESS as Handle
}

#[unsafe(no_mangle)]
pub extern "C" fn GetCurrentThread() -> Handle {
    PSEUDO_THREAD as Handle
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetThreadId(h: Handle) -> u32 {
    if h as isize == PSEUDO_THREAD {
        return tid();
    }
    handles::with(|t| match t.objs.get(&(h as usize)) {
        Some((Obj::Thread { tid, .. }, _)) | Some((Obj::ThreadRef { tid }, _)) => *tid,
        _ => 0,
    })
}

// ---------------------------------------------------------------------------------------------
// Events, mutexes, timers

#[unsafe(no_mangle)]
pub unsafe extern "C" fn CreateEventW(_attrs: *const c_void, manual: i32, initial: i32, name: *const u16) -> Handle {
    let name = unsafe { wstr(name) };
    handles::with(|t| {
        if let Some(n) = &name
            && let Some(h) = t.by_name(n)
        {
            set_last_error(super::ERROR_ALREADY_EXISTS);
            return h as Handle;
        }
        set_last_error(0);
        t.insert(Obj::Event { manual: manual != 0, set: initial != 0 }, name)
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn OpenEventW(_access: u32, _inherit: i32, name: *const u16) -> Handle {
    let Some(name) = (unsafe { wstr(name) }) else {
        return std::ptr::null_mut();
    };
    match handles::with(|t| t.by_name(&name)) {
        Some(h) => h as Handle,
        None => {
            set_last_error(super::ERROR_FILE_NOT_FOUND);
            std::ptr::null_mut()
        }
    }
}

fn set_event(h: Handle, v: bool) -> i32 {
    let ok = handles::with(|t| match t.objs.get_mut(&(h as usize)) {
        Some((Obj::Event { set, .. }, _)) => {
            *set = v;
            true
        }
        _ => false,
    });
    if ok {
        handles::notify(h as usize);
        1
    } else {
        set_last_error(super::ERROR_INVALID_HANDLE);
        0
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn SetEvent(h: Handle) -> i32 {
    set_event(h, true)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ResetEvent(h: Handle) -> i32 {
    set_event(h, false)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn CreateMutexW(_attrs: *const c_void, initial_owner: i32, name: *const u16) -> Handle {
    let name = unsafe { wstr(name) };
    handles::with(|t| {
        if let Some(n) = &name
            && let Some(h) = t.by_name(n)
        {
            set_last_error(super::ERROR_ALREADY_EXISTS);
            return h as Handle;
        }
        set_last_error(0);
        let owner = (initial_owner != 0).then(tid);
        t.insert(Obj::Mutex { owner, count: owner.is_some() as u32 }, name)
    })
}

/// Named objects are this process's only (no other instance can be seen): opening one of
/// another process finds nothing.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn OpenMutexW(_access: u32, _inherit: i32, name: *const u16) -> Handle {
    unsafe { OpenEventW(0, 0, name) }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn CreateWaitableTimerExW(_attrs: *const c_void, name: *const u16, flags: u32, _access: u32) -> Handle {
    let name = unsafe { wstr(name) };
    // CREATE_WAITABLE_TIMER_MANUAL_RESET = 1
    handles::with(|t| t.insert(Obj::Timer { manual: flags & 1 != 0, due: None, signaled: false }, name))
}

/// `due`: 100 ns units, negative relative, positive absolute (FILETIME; taken as relative to now
/// from the epoch, which the port does not use).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn SetWaitableTimer(h: Handle, due: *const i64, _period: i32, _apc: *const c_void, _arg: *const c_void, _resume: i32) -> i32 {
    let d = unsafe { *due };
    let at = if d < 0 {
        Instant::now() + Duration::from_nanos((-d) as u64 * 100)
    } else {
        let now_ft = (std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_nanos() / 100) as i64 + 116_444_736_000_000_000;
        Instant::now() + Duration::from_nanos(d.saturating_sub(now_ft).max(0) as u64 * 100)
    };
    let ok = handles::with(|t| match t.objs.get_mut(&(h as usize)) {
        Some((Obj::Timer { due, signaled, .. }, _)) => {
            *due = Some(at);
            *signaled = false;
            true
        }
        _ => false,
    });
    handles::notify(h as usize);
    ok as i32
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn CancelWaitableTimer(h: Handle) -> i32 {
    handles::with(|t| {
        if let Some((Obj::Timer { due, .. }, _)) = t.objs.get_mut(&(h as usize)) {
            *due = None;
        }
    });
    1
}

// ---------------------------------------------------------------------------------------------
// Waits

enum Check {
    Signaled,
    Not(Option<Instant>),
    Bad,
}

/// Whether `h` is signaled now (taking it: auto-reset events and timers, mutex ownership) or
/// when it may be (a timer's due time).
fn check(t: &mut handles::Table, h: usize, take: bool, now: Instant) -> Check {
    let me = tid();
    match t.objs.get_mut(&h) {
        Some((Obj::Event { manual, set }, _)) => {
            if *set {
                if take && !*manual {
                    *set = false;
                }
                Check::Signaled
            } else {
                Check::Not(None)
            }
        }
        Some((Obj::Mutex { owner, count }, _)) => match owner {
            None => {
                if take {
                    *owner = Some(me);
                    *count = 1;
                }
                Check::Signaled
            }
            Some(o) if *o == me => {
                if take {
                    *count += 1;
                }
                Check::Signaled
            }
            _ => Check::Not(None),
        },
        Some((Obj::Timer { manual, due, signaled }, _)) => {
            if let Some(d) = *due
                && d <= now
            {
                *signaled = true;
                *due = None;
            }
            if *signaled {
                if take && !*manual {
                    *signaled = false;
                }
                Check::Signaled
            } else {
                Check::Not(*due)
            }
        }
        Some((Obj::Thread { exit, .. }, _)) => {
            if exit.is_some() {
                Check::Signaled
            } else {
                Check::Not(None)
            }
        }
        _ => Check::Bad,
    }
}

fn wait(handles_: &[usize], all: bool, ms: u32) -> u32 {
    let deadline = (ms != INFINITE).then(|| Instant::now() + Duration::from_millis(ms as u64));
    thread_local! {
        static PARKER: std::sync::Arc<handles::Parker> = std::sync::Arc::new(handles::Parker::default());
    }
    let me = PARKER.with(|p| p.clone());
    let mut g = TABLE.lock().unwrap_or_else(|e| e.into_inner());
    loop {
        let now = Instant::now();
        let t = g.get_or_insert_with(|| handles::Table { objs: Default::default(), next: 0x1000, waiters: Default::default() });
        let mut wake = deadline;
        if all {
            let mut ready = true;
            for &h in handles_ {
                match check(t, h, false, now) {
                    Check::Signaled => {}
                    Check::Not(d) => {
                        ready = false;
                        wake = min_opt(wake, d);
                    }
                    Check::Bad => {
                        set_last_error(super::ERROR_INVALID_HANDLE);
                        return WAIT_FAILED;
                    }
                }
            }
            if ready {
                for &h in handles_ {
                    check(t, h, true, now);
                }
                return WAIT_OBJECT_0;
            }
        } else {
            for (i, &h) in handles_.iter().enumerate() {
                match check(t, h, true, now) {
                    Check::Signaled => return WAIT_OBJECT_0 + i as u32,
                    Check::Not(d) => wake = min_opt(wake, d),
                    Check::Bad => {
                        set_last_error(super::ERROR_INVALID_HANDLE);
                        return WAIT_FAILED;
                    }
                }
            }
        }
        if let Some(d) = deadline
            && now >= d
        {
            return WAIT_TIMEOUT;
        }
        // (The flag cleared and the parker registered under the table's lock: a change after
        // the checks above finds it and wakes it.)
        *me.woken.lock().unwrap_or_else(|e| e.into_inner()) = false;
        for &h in handles_ {
            t.waiters.entry(h).or_default().push(me.clone());
        }
        drop(g);
        {
            let mut f = me.woken.lock().unwrap_or_else(|e| e.into_inner());
            while !*f {
                match wake {
                    Some(w) => {
                        let now = Instant::now();
                        if now >= w {
                            break;
                        }
                        f = me.cv.wait_timeout(f, w - now).unwrap_or_else(|e| e.into_inner()).0;
                    }
                    None => f = me.cv.wait(f).unwrap_or_else(|e| e.into_inner()),
                }
            }
        }
        g = TABLE.lock().unwrap_or_else(|e| e.into_inner());
        let t = g.get_or_insert_with(|| handles::Table { objs: Default::default(), next: 0x1000, waiters: Default::default() });
        for &h in handles_ {
            if let Some(v) = t.waiters.get_mut(&h) {
                v.retain(|p| !std::sync::Arc::ptr_eq(p, &me));
                if v.is_empty() {
                    t.waiters.remove(&h);
                }
            }
        }
    }
}

fn min_opt(a: Option<Instant>, b: Option<Instant>) -> Option<Instant> {
    match (a, b) {
        (Some(a), Some(b)) => Some(a.min(b)),
        (a, None) => a,
        (None, b) => b,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn WaitForSingleObject(h: Handle, ms: u32) -> u32 {
    wait(&[h as usize], false, ms)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn WaitForMultipleObjects(n: u32, hs: *const Handle, all: i32, ms: u32) -> u32 {
    let v: Vec<usize> = unsafe { std::slice::from_raw_parts(hs, n as usize) }.iter().map(|h| *h as usize).collect();
    wait(&v, all != 0, ms)
}

// ---------------------------------------------------------------------------------------------
// Threads

type StartRoutine = unsafe extern "C" fn(*mut c_void) -> u32;

struct SendPtr(*mut c_void);
unsafe impl Send for SendPtr {}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn CreateThread(_attrs: *const c_void, stack: usize, start: Option<StartRoutine>, param: *mut c_void, flags: u32, out_tid: *mut u32) -> Handle {
    let Some(start) = start else {
        set_last_error(super::ERROR_INVALID_PARAMETER);
        return std::ptr::null_mut();
    };
    let gate = (flags & CREATE_SUSPENDED != 0).then(|| Arc::new((std::sync::Mutex::new(false), std::sync::Condvar::new())));
    let h = handles::with(|t| t.insert(Obj::Thread { tid: 0, exit: None, suspended_start: gate.clone() }, None)) as usize;
    let (tx, rx) = std::sync::mpsc::channel();
    let p = SendPtr(param);
    let stack = if stack == 0 { 8 << 20 } else { stack.max(64 << 10) };
    let r = std::thread::Builder::new().stack_size(stack).spawn(move || {
        let p = p;
        let _ = tx.send(tid());
        if let Some(g) = gate {
            let mut go = g.0.lock().unwrap();
            while !*go {
                go = g.1.wait(go).unwrap();
            }
        }
        let code = unsafe { start(p.0) };
        handles::with(|t| {
            if let Some((Obj::Thread { exit, .. }, _)) = t.objs.get_mut(&h) {
                *exit = Some(code);
            }
        });
        handles::notify(h);
    });
    if r.is_err() {
        handles::with(|t| t.objs.remove(&h));
        set_last_error(super::ERROR_NOT_ENOUGH_MEMORY);
        return std::ptr::null_mut();
    }
    let id = rx.recv().unwrap_or(0);
    handles::with(|t| {
        if let Some((Obj::Thread { tid, .. }, _)) = t.objs.get_mut(&h) {
            *tid = id;
        }
    });
    if !out_tid.is_null() {
        unsafe { *out_tid = id };
    }
    h as Handle
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetExitCodeThread(h: Handle, code: *mut u32) -> i32 {
    let c = handles::with(|t| match t.objs.get(&(h as usize)) {
        Some((Obj::Thread { exit, .. }, _)) => Some(exit.unwrap_or(STILL_ACTIVE)),
        _ => None,
    });
    match c {
        Some(c) => {
            unsafe { *code = c };
            1
        }
        None => 0,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn OpenThread(_access: u32, _inherit: i32, id: u32) -> Handle {
    let h = handles::with(|t| t.insert(Obj::ThreadRef { tid: id }, None));
    opened::put(h as usize, id);
    h
}

/// The threads opened by `OpenThread`, found without a lock: Suspend/ResumeThread run while the
/// threads they stopped stand wherever they stood, the handle table's lock held perhaps (the
/// imports' gate suspends every title thread: a second suspension then waited for a lock its
/// first had stopped, the game frozen at its first frame, 2026-12-16).
mod opened {
    use std::sync::atomic::{AtomicU32, AtomicUsize, Ordering};
    const N: usize = 4096;
    static H: [AtomicUsize; N] = [const { AtomicUsize::new(0) }; N];
    static P: [AtomicU32; N] = [const { AtomicU32::new(0) }; N];
    pub fn put(h: usize, port: u32) {
        for i in 0..N {
            let k = (h.wrapping_mul(0x9E37_79B9) + i) % N;
            if H[k].load(Ordering::Acquire) == h {
                P[k].store(port, Ordering::Release);
                return;
            }
            if H[k].load(Ordering::Acquire) == 0 {
                P[k].store(port, Ordering::Release);
                if H[k].compare_exchange(0, h, Ordering::AcqRel, Ordering::Acquire).is_ok() {
                    return;
                }
            }
        }
    }
    pub fn get(h: usize) -> Option<u32> {
        for i in 0..N {
            let k = (h.wrapping_mul(0x9E37_79B9) + i) % N;
            match H[k].load(Ordering::Acquire) {
                0 => return None,
                x if x == h => return Some(P[k].load(Ordering::Acquire)),
                _ => {}
            }
        }
        None
    }
}

fn mach_port_of(h: Handle) -> Option<u32> {
    if h as isize == PSEUDO_THREAD {
        return Some(tid());
    }
    if let Some(p) = opened::get(h as usize) {
        return Some(p);
    }
    handles::with(|t| match t.objs.get(&(h as usize)) {
        Some((Obj::Thread { tid, .. }, _)) | Some((Obj::ThreadRef { tid }, _)) => Some(*tid),
        _ => None,
    })
}

unsafe extern "C" {
    fn thread_suspend(t: u32) -> i32;
    fn thread_resume(t: u32) -> i32;
    fn thread_info(t: u32, flavor: u32, out: *mut i32, n: *mut u32) -> i32;
}

/// The CPU time (ns) of the thread behind `h`: None where it is the calling thread, Some(None)
/// where it is gone.
pub(super) fn other_thread_cpu_ns(h: Handle) -> Option<Option<u64>> {
    let p = match mach_port_of(h) {
        Some(p) if p == tid() => return None,
        Some(p) => p,
        None => return Some(None),
    };
    // (thread_basic_info: user and system time, each seconds and microseconds.)
    let (mut b, mut n) = ([0i32; 10], 10u32);
    if unsafe { thread_info(p, 3, b.as_mut_ptr(), &mut n) } != 0 {
        return Some(None);
    }
    Some(Some((b[0] + b[2]) as u64 * 1_000_000_000 + (b[1] + b[3]) as u64 * 1000))
}

/// Every core's stores made visible to the caller: a page's protection changed, which makes the
/// kernel shoot down every core's TLB entries for it (an interrupt on each core that ran the
/// process, a full barrier there), as Windows' own does.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn FlushProcessWriteBuffers() {
    static PAGE: std::sync::OnceLock<usize> = std::sync::OnceLock::new();
    let p = *PAGE.get_or_init(|| unsafe { libc::mmap(std::ptr::null_mut(), 16384, libc::PROT_READ | libc::PROT_WRITE, libc::MAP_PRIVATE | libc::MAP_ANON, -1, 0) as usize });
    static LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _g = LOCK.lock();
    std::sync::atomic::fence(std::sync::atomic::Ordering::SeqCst);
    unsafe {
        libc::mprotect(p as *mut c_void, 16384, libc::PROT_READ | libc::PROT_WRITE);
        std::ptr::write_volatile(p as *mut u8, 1);
        libc::mprotect(p as *mut c_void, 16384, libc::PROT_READ);
    }
    std::sync::atomic::fence(std::sync::atomic::Ordering::SeqCst);
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn SuspendThread(h: Handle) -> u32 {
    match mach_port_of(h) {
        Some(p) if unsafe { thread_suspend(p) } == 0 => 0,
        _ => u32::MAX,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn ResumeThread(h: Handle) -> u32 {
    // (An opened thread's: no lock, `opened`.)
    if let Some(p) = opened::get(h as usize) {
        return if unsafe { thread_resume(p) } == 0 { 1 } else { u32::MAX };
    }
    // A thread created suspended starts here.
    let gate = handles::with(|t| match t.objs.get_mut(&(h as usize)) {
        Some((Obj::Thread { suspended_start, .. }, _)) => suspended_start.take(),
        _ => None,
    });
    if let Some(g) = gate {
        *g.0.lock().unwrap() = true;
        g.1.notify_all();
        return 1;
    }
    match mach_port_of(h) {
        Some(p) if unsafe { thread_resume(p) } == 0 => 1,
        _ => u32::MAX,
    }
}

/// Windows' priorities onto macOS QoS for the calling thread (other threads: accepted, unchanged).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn SetThreadPriority(h: Handle, prio: i32) -> i32 {
    if h as isize == PSEUDO_THREAD || mach_port_of(h) == Some(tid()) {
        // QOS_CLASS_USER_INTERACTIVE 0x21, USER_INITIATED 0x19, DEFAULT 0x15, UTILITY 0x11
        let qos = match prio {
            p if p >= 2 => 0x21,
            1 => 0x19,
            0 => 0x15,
            _ => 0x11,
        };
        unsafe extern "C" {
            fn pthread_set_qos_class_self_np(qos: u32, rel: i32) -> i32;
        }
        unsafe { pthread_set_qos_class_self_np(qos, 0) };
    }
    1
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn SetThreadDescription(h: Handle, name: *const u16) -> i32 {
    if (h as isize == PSEUDO_THREAD || mach_port_of(h) == Some(tid()))
        && let Some(n) = unsafe { wstr(name) }
        && let Ok(c) = std::ffi::CString::new(n.chars().take(63).collect::<String>())
    {
        unsafe { libc::pthread_setname_np(c.as_ptr()) };
    }
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn SetThreadAffinityMask(_h: Handle, _mask: usize) -> usize {
    // No thread affinity on macOS: accepted (the previous mask: every CPU).
    cpu_mask()
}

pub fn cpu_mask() -> usize {
    let n = std::thread::available_parallelism().map(|n| n.get()).unwrap_or(1).min(63);
    (1usize << n) - 1
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetProcessAffinityMask(_h: Handle, process: *mut usize, system: *mut usize) -> i32 {
    unsafe {
        *process = cpu_mask();
        *system = cpu_mask();
    }
    1
}

#[unsafe(no_mangle)]
pub extern "C" fn GetCurrentProcessorNumber() -> u32 {
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetCurrentThreadStackLimits(low: *mut usize, high: *mut usize) {
    unsafe {
        let me = libc::pthread_self();
        let hi = libc::pthread_get_stackaddr_np(me) as usize;
        let size = libc::pthread_get_stacksize_np(me);
        *high = hi;
        *low = hi - size;
    }
}

// ---------------------------------------------------------------------------------------------
// WaitOnAddress (macOS 14.4+: os_sync_wait_on_address)

unsafe extern "C" {
    fn os_sync_wait_on_address(addr: *mut c_void, value: u64, size: usize, flags: u32) -> i32;
    fn os_sync_wait_on_address_with_timeout(addr: *mut c_void, value: u64, size: usize, flags: u32, clock: u32, timeout_ns: u64) -> i32;
    fn os_sync_wake_by_address_any(addr: *mut c_void, size: usize, flags: u32) -> i32;
    fn os_sync_wake_by_address_all(addr: *mut c_void, size: usize, flags: u32) -> i32;
}
const OS_CLOCK_MACH_ABSOLUTE_TIME: u32 = 32;

/// Sizes 4 and 8 wait in the kernel; 1 and 2 (unused by the port) poll.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn WaitOnAddress(addr: *const c_void, cmp: *const c_void, size: usize, ms: u32) -> i32 {
    unsafe {
        let read = |p: *const c_void| -> u64 {
            match size {
                1 => std::ptr::read_volatile(p as *const u8) as u64,
                2 => std::ptr::read_volatile(p as *const u16) as u64,
                4 => std::ptr::read_volatile(p as *const u32) as u64,
                _ => std::ptr::read_volatile(p as *const u64),
            }
        };
        let want = read(cmp);
        if read(addr) != want {
            return 1;
        }
        let r = if size == 4 || size == 8 {
            if ms == INFINITE {
                os_sync_wait_on_address(addr as *mut c_void, want, size, 0)
            } else {
                // (mach absolute time is in ns under Rosetta and on these Macs' timebase 1/1 for
                // x86-64 processes; the timeout is a bound, not an exact time.)
                os_sync_wait_on_address_with_timeout(addr as *mut c_void, want, size, 0, OS_CLOCK_MACH_ABSOLUTE_TIME, ms as u64 * 1_000_000)
            }
        } else {
            std::thread::sleep(Duration::from_micros(50));
            0
        };
        if r < 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ETIMEDOUT) {
            set_last_error(1460); // ERROR_TIMEOUT
            return 0;
        }
        1
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn WakeByAddressAll(addr: *const c_void) {
    unsafe {
        os_sync_wake_by_address_all(addr as *mut c_void, 8, 0);
        os_sync_wake_by_address_all(addr as *mut c_void, 4, 0);
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn WakeByAddressSingle(addr: *const c_void) {
    unsafe {
        os_sync_wake_by_address_any(addr as *mut c_void, 8, 0);
        os_sync_wake_by_address_any(addr as *mut c_void, 4, 0);
    }
}
