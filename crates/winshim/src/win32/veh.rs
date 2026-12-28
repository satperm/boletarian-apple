//! Vectored exception handling on signals.
//!
//! SIGSEGV/SIGBUS/SIGILL/SIGTRAP/SIGFPE become an `EXCEPTION_RECORD` and a `CONTEXT` built from
//! the signal's machine context; the registered handlers run in order (first-registered with
//! `first != 0` in front). A handler returning `EXCEPTION_CONTINUE_EXECUTION` (-1) resumes with the
//! general registers, RIP and flags it left in the `CONTEXT` (vector registers are read only:
//! the faulting code's are kept as they were). When none takes it, the unhandled filter runs, then
//! the signal's default action (the process ends; macOS writes its crash report).
//!
//! Windows differences kept in mind by the callers' code paths:
//! - a breakpoint's RIP is the int3's own byte (macOS reports the byte after it): adjusted here;
//! - an access violation's first parameter is 0 read, 1 write, 8 execute: a write is told by the
//!   page fault's error code (bit 1), an execute by RIP at the faulting address.

use std::ffi::c_void;
use std::sync::Mutex;
use windows_sys::Win32::System::Diagnostics::Debug::{CONTEXT, EXCEPTION_POINTERS};

type Handler = unsafe extern "C" fn(*mut EXCEPTION_POINTERS) -> i32;

static HANDLERS: Mutex<Vec<(usize, Handler)>> = Mutex::new(Vec::new());
static NEXT_ID: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(1);
static FILTER: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
static INSTALLED: std::sync::Once = std::sync::Once::new();

#[cfg(target_arch = "x86_64")]
#[repr(C)]
struct ExceptionState {
    trapno: u16,
    cpu: u16,
    err: u32,
    faultvaddr: u64,
}

#[cfg(target_arch = "x86_64")]
#[repr(C)]
struct ThreadState {
    rax: u64,
    rbx: u64,
    rcx: u64,
    rdx: u64,
    rdi: u64,
    rsi: u64,
    rbp: u64,
    rsp: u64,
    r8: u64,
    r9: u64,
    r10: u64,
    r11: u64,
    r12: u64,
    r13: u64,
    r14: u64,
    r15: u64,
    rip: u64,
    rflags: u64,
    cs: u64,
    fs: u64,
    gs: u64,
}

/// The start of `__darwin_mcontext64` (x86-64): exception state, thread state, then the float
/// state (MXCSR at +32, XMM0-15 at +168 of it).
#[cfg(target_arch = "x86_64")]
#[repr(C)]
struct MContext {
    es: ExceptionState,
    ss: ThreadState,
    fs: [u8; 512],
}


/// The native arm64 process (F4): `__darwin_mcontext64` of arm64, shown to the handlers as an
/// x86-64 CONTEXT (windows-sys keeps x86-64 shapes there, scripts/macos/windows_sys_mac.sh):
/// RIP the pc, RSP the sp, RBP the fp, RAX..R15 x0..x15. What the handlers act on is the faulting
/// address; the registers are for their reports.
#[cfg(target_arch = "aarch64")]
#[repr(C)]
struct MContext {
    far: u64,
    esr: u32,
    exception: u32,
    x: [u64; 29],
    fp: u64,
    lr: u64,
    sp: u64,
    pc: u64,
    cpsr: u32,
    flags: u32,
}

#[cfg(target_arch = "aarch64")]
unsafe fn to_context(m: &MContext) -> CONTEXT {
    let mut c: CONTEXT = unsafe { std::mem::zeroed() };
    c.ContextFlags = CONTEXT_FULL;
    c.Rax = m.x[0];
    c.Rcx = m.x[1];
    c.Rdx = m.x[2];
    c.Rbx = m.x[3];
    c.Rsi = m.x[4];
    c.Rdi = m.x[5];
    c.R8 = m.x[8];
    c.R9 = m.x[9];
    c.R10 = m.x[10];
    c.R11 = m.x[11];
    c.R12 = m.x[12];
    c.R13 = m.x[13];
    c.R14 = m.x[14];
    c.R15 = m.x[15];
    c.Rbp = m.fp;
    c.Rsp = m.sp;
    c.Rip = m.pc;
    c.EFlags = m.cpsr;
    c
}

#[cfg(target_arch = "aarch64")]
fn from_context(c: &CONTEXT, m: &mut MContext) {
    m.pc = c.Rip;
    m.sp = c.Rsp;
}

/// The runtime's first look at a signal (the lifted code's own uses: a call of the host into the
/// game's bytes, `rt_arm64.c`): nonzero when it took it. Set once at start-up.
pub static PRE_SIGNAL: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

/// A look at an access fault before anything else (the native executor's guarded pages, `addr`
/// the faulting address): nonzero when it took it (the page made writable, the access retried).
/// Set once at start-up.
pub static PRE_FAULT: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

/// As `PRE_FAULT`, given the place too: the address, the pc, lr and fp (a test of the runtime's).
pub static TEST_FAULT: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

const EXCEPTION_ACCESS_VIOLATION: u32 = 0xC000_0005;
const EXCEPTION_ILLEGAL_INSTRUCTION: u32 = 0xC000_001D;
const EXCEPTION_BREAKPOINT: u32 = 0x8000_0003;
const EXCEPTION_SINGLE_STEP: u32 = 0x8000_0004;
const EXCEPTION_INT_DIVIDE_BY_ZERO: u32 = 0xC000_0094;
const EXCEPTION_FLT_INVALID_OPERATION: u32 = 0xC000_0090;
const CONTEXT_FULL: u32 = 0x0010_000B;

fn install() {
    INSTALLED.call_once(|| unsafe {
        for sig in [libc::SIGSEGV, libc::SIGBUS, libc::SIGILL, libc::SIGTRAP, libc::SIGFPE] {
            let mut sa: libc::sigaction = std::mem::zeroed();
            sa.sa_sigaction = on_signal as usize;
            sa.sa_flags = libc::SA_SIGINFO | libc::SA_NODEFER;
            libc::sigemptyset(&mut sa.sa_mask);
            libc::sigaction(sig, &sa, std::ptr::null_mut());
        }
    });
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn AddVectoredExceptionHandler(first: u32, handler: Option<Handler>) -> *mut c_void {
    let Some(h) = handler else {
        return std::ptr::null_mut();
    };
    install();
    let id = NEXT_ID.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let mut g = HANDLERS.lock().unwrap();
    if first != 0 {
        g.insert(0, (id, h));
    } else {
        g.push((id, h));
    }
    id as *mut c_void
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn RemoveVectoredExceptionHandler(id: *const c_void) -> u32 {
    let mut g = HANDLERS.lock().unwrap();
    let n = g.len();
    g.retain(|(i, _)| *i != id as usize);
    (g.len() != n) as u32
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn SetUnhandledExceptionFilter(f: usize) -> usize {
    install();
    FILTER.swap(f, std::sync::atomic::Ordering::AcqRel)
}

#[cfg(target_arch = "x86_64")]
unsafe fn to_context(m: &MContext) -> CONTEXT {
    let mut c: CONTEXT = unsafe { std::mem::zeroed() };
    let s = &m.ss;
    c.ContextFlags = CONTEXT_FULL;
    c.Rax = s.rax;
    c.Rbx = s.rbx;
    c.Rcx = s.rcx;
    c.Rdx = s.rdx;
    c.Rdi = s.rdi;
    c.Rsi = s.rsi;
    c.Rbp = s.rbp;
    c.Rsp = s.rsp;
    c.R8 = s.r8;
    c.R9 = s.r9;
    c.R10 = s.r10;
    c.R11 = s.r11;
    c.R12 = s.r12;
    c.R13 = s.r13;
    c.R14 = s.r14;
    c.R15 = s.r15;
    c.Rip = s.rip;
    c.EFlags = s.rflags as u32;
    c.SegCs = s.cs as u16;
    c.MxCsr = u32::from_le_bytes(m.fs[32..36].try_into().unwrap());
    // (XMM0-15 for the reports: the CONTEXT's legacy save area, FltSave.XmmRegisters at +160.)
    unsafe {
        let save = std::ptr::addr_of_mut!(c.Anonymous) as *mut u8;
        std::ptr::copy_nonoverlapping(m.fs.as_ptr().add(168), save.add(160), 256);
    }
    c
}

#[cfg(target_arch = "x86_64")]
fn from_context(c: &CONTEXT, m: &mut MContext) {
    let s = &mut m.ss;
    s.rax = c.Rax;
    s.rbx = c.Rbx;
    s.rcx = c.Rcx;
    s.rdx = c.Rdx;
    s.rdi = c.Rdi;
    s.rsi = c.Rsi;
    s.rbp = c.Rbp;
    s.rsp = c.Rsp;
    s.r8 = c.R8;
    s.r9 = c.R9;
    s.r10 = c.R10;
    s.r11 = c.R11;
    s.r12 = c.R12;
    s.r13 = c.R13;
    s.r14 = c.R14;
    s.r15 = c.R15;
    s.rip = c.Rip;
    s.rflags = c.EFlags as u64;
}

unsafe extern "C" fn on_signal(sig: i32, info: *mut libc::siginfo_t, uc: *mut c_void) {
    unsafe {
        #[cfg(target_arch = "aarch64")]
        {
            let tf = TEST_FAULT.load(std::sync::atomic::Ordering::Acquire);
            if tf != 0 && (sig == libc::SIGBUS || sig == libc::SIGSEGV) {
                let m = &*((*(uc as *mut libc::ucontext_t)).uc_mcontext as *mut MContext);
                let f: unsafe extern "C" fn(u64, u64, u64, u64) -> i32 = std::mem::transmute(tf);
                if f((*info).si_addr as u64, m.pc, m.lr, m.fp) != 0 {
                    return;
                }
            }
        }
        let pf = PRE_FAULT.load(std::sync::atomic::Ordering::Acquire);
        if pf != 0 && (sig == libc::SIGBUS || sig == libc::SIGSEGV) {
            let f: unsafe extern "C" fn(u64) -> i32 = std::mem::transmute(pf);
            if f((*info).si_addr as u64) != 0 {
                return;
            }
        }
        let pre = PRE_SIGNAL.load(std::sync::atomic::Ordering::Acquire);
        if pre != 0 {
            let f: unsafe extern "C" fn(i32, *mut libc::siginfo_t, *mut c_void) -> i32 = std::mem::transmute(pre);
            if f(sig, info, uc) != 0 {
                return;
            }
        }
        let uc = uc as *mut libc::ucontext_t;
        let m = &mut *((*uc).uc_mcontext as *mut MContext);
        let addr = (*info).si_addr as u64;
        let mut rec: windows_sys::Win32::System::Diagnostics::Debug::EXCEPTION_RECORD = std::mem::zeroed();
        let mut ctx = to_context(m);
        #[cfg(target_arch = "x86_64")]
        let trap = m.es.trapno;
        #[cfg(target_arch = "x86_64")]
        let (pc, write) = (m.ss.rip, m.es.err & 2 != 0);
        // (arm64: ESR's WnR; an atomic, LSE or exclusive, reports a read on a page it may not
        // write: counted a write, as rt_arm64.c's handler of ISS does.)
        #[cfg(target_arch = "aarch64")]
        let trap = 0u16;
        #[cfg(target_arch = "aarch64")]
        let (pc, write) = (m.pc, m.esr & 0x40 != 0 || {
            let insn = if m.pc != addr { std::ptr::read_volatile(m.pc as *const u32) } else { 0 };
            (insn & 0x3f20_0c00) == 0x3820_0000 || (insn & 0x3fa0_7c00) == 0x08a0_7c00 || (insn & 0xbfa0_7c00) == 0x0820_7c00 || (insn & 0x3f00_0000) == 0x0800_0000
        });
        let (code, breakpoint) = match sig {
            libc::SIGSEGV | libc::SIGBUS => {
                let kind = if pc == addr {
                    8
                } else if write {
                    1
                } else {
                    0
                };
                rec.NumberParameters = 2;
                rec.ExceptionInformation[0] = kind;
                rec.ExceptionInformation[1] = addr as usize;
                (EXCEPTION_ACCESS_VIOLATION, false)
            }
            libc::SIGILL => (EXCEPTION_ILLEGAL_INSTRUCTION, false),
            libc::SIGTRAP if trap == 1 => (EXCEPTION_SINGLE_STEP, false),
            libc::SIGTRAP => (EXCEPTION_BREAKPOINT, true),
            libc::SIGFPE if (*info).si_code == 7 /* FPE_INTDIV */ => (EXCEPTION_INT_DIVIDE_BY_ZERO, false),
            _ => (EXCEPTION_FLT_INVALID_OPERATION, false),
        };
        if breakpoint && cfg!(target_arch = "x86_64") {
            // Windows reports the int3's own byte.
            ctx.Rip = ctx.Rip.wrapping_sub(1);
        }
        rec.ExceptionCode = code as i32;
        rec.ExceptionAddress = ctx.Rip as *mut c_void;
        let mut ptrs = EXCEPTION_POINTERS { ExceptionRecord: &mut rec, ContextRecord: &mut ctx };
        let handlers: Vec<Handler> = match HANDLERS.try_lock() {
            Ok(g) => g.iter().map(|(_, h)| *h).collect(),
            // (A fault while the list is being changed: no handler can run safely.)
            Err(_) => Vec::new(),
        };
        for h in handlers {
            if h(&mut ptrs) == -1 {
                from_context(&ctx, m);
                return;
            }
        }
        let f = FILTER.load(std::sync::atomic::Ordering::Acquire);
        if f != 0 {
            let filter: Handler = std::mem::transmute(f);
            if filter(&mut ptrs) == -1 {
                from_context(&ctx, m);
                return;
            }
        }
        // Nobody took it: the default action on return (the fault repeats and ends the process).
        let mut sa: libc::sigaction = std::mem::zeroed();
        sa.sa_sigaction = libc::SIG_DFL;
        libc::sigaction(sig, &sa, std::ptr::null_mut());
        if breakpoint || sig == libc::SIGTRAP {
            libc::raise(sig);
        }
    }
}
