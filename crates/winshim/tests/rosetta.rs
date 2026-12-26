//! The macOS bring-up's assumptions, checked under Rosetta 2 (x86_64-apple-darwin):
//! signal-based vectored exception handling (write faults, the write bit, YMM and the red zone
//! kept), and GS-relative reads of a pthread key's slot (the guest TLS slot).
#![cfg(all(target_os = "macos", target_arch = "x86_64"))]

use std::ffi::c_void;
use std::sync::atomic::{AtomicU64, Ordering};
use windows_sys::Win32::System::Diagnostics::Debug::EXCEPTION_POINTERS;

unsafe extern "C" {
    fn VirtualAlloc(a: *const c_void, n: usize, kind: u32, prot: u32) -> *mut c_void;
    fn VirtualProtect(a: *const c_void, n: usize, prot: u32, old: *mut u32) -> i32;
    fn AddVectoredExceptionHandler(first: u32, h: Option<unsafe extern "C" fn(*mut EXCEPTION_POINTERS) -> i32>) -> *mut c_void;
    fn RemoveVectoredExceptionHandler(h: *const c_void) -> u32;
}
// (The definitions come from winshim; this keeps the crate linked.)
#[allow(unused_imports)]
use winshim::win32::mem as _keep;

static PAGE: AtomicU64 = AtomicU64::new(0);
static KIND: AtomicU64 = AtomicU64::new(99);
static FAULTS: AtomicU64 = AtomicU64::new(0);
static SERIAL: std::sync::Mutex<()> = std::sync::Mutex::new(());

unsafe extern "C" fn unprotect(p: *mut EXCEPTION_POINTERS) -> i32 {
    unsafe {
        let r = &*(*p).ExceptionRecord;
        let page = PAGE.load(Ordering::Relaxed);
        if r.ExceptionCode as u32 == 0xC000_0005 && (r.ExceptionInformation[1] as u64 & !0xfff) == page {
            KIND.store(r.ExceptionInformation[0] as u64, Ordering::Relaxed);
            FAULTS.fetch_add(1, Ordering::Relaxed);
            let mut old = 0;
            VirtualProtect(page as *const c_void, 4096, 0x04, &mut old);
            return -1;
        }
        0
    }
}

fn ro_page() -> u64 {
    let p = unsafe { VirtualAlloc(std::ptr::null(), 4096, 0x3000, 0x02) } as u64;
    assert_ne!(p, 0);
    PAGE.store(p, Ordering::Relaxed);
    p
}

#[test]
fn write_fault_continues_with_write_bit() {
    let _s = SERIAL.lock().unwrap();
    let p = ro_page();
    let h = unsafe { AddVectoredExceptionHandler(1, Some(unprotect)) };
    FAULTS.store(0, Ordering::Relaxed);
    unsafe { std::ptr::write_volatile(p as *mut u32, 0x1234) };
    assert_eq!(unsafe { std::ptr::read_volatile(p as *const u32) }, 0x1234);
    assert_eq!(FAULTS.load(Ordering::Relaxed), 1);
    assert_eq!(KIND.load(Ordering::Relaxed), 1, "access kind: 1 = write");
    unsafe { RemoveVectoredExceptionHandler(h) };
}

#[test]
fn handled_fault_keeps_ymm() {
    let _s = SERIAL.lock().unwrap();
    let page = ro_page();
    let h = unsafe { AddVectoredExceptionHandler(1, Some(unprotect)) };
    let src: [u64; 8] = [1, 2, 3, 4, 5, 6, 7, 0x8888_8888_8888_8888];
    let mut out = [0u64; 8];
    unsafe {
        std::arch::asm!(
            "vmovdqu ymm1, [{s}]",
            "vmovdqu ymm14, [{s} + 32]",
            "mov dword ptr [{p}], 1",
            "vmovdqu [{o}], ymm1",
            "vmovdqu [{o} + 32], ymm14",
            "vzeroupper",
            s = in(reg) src.as_ptr(), p = in(reg) page, o = in(reg) out.as_mut_ptr(),
            out("ymm1") _, out("ymm14") _,
        );
        RemoveVectoredExceptionHandler(h);
    }
    assert_eq!(out, src);
}

#[test]
fn handled_fault_keeps_red_zone() {
    let _s = SERIAL.lock().unwrap();
    let page = ro_page();
    let h = unsafe { AddVectoredExceptionHandler(1, Some(unprotect)) };
    let mut out = [0u64; 16];
    unsafe {
        std::arch::asm!(
            // 16 markers in rsp-8 .. rsp-128, the fault, then read them back.
            "mov rcx, 1",
            "2:",
            "mov rax, rsp",
            "lea rdx, [rcx*8]",
            "sub rax, rdx",
            "mov rdx, 0x5a5a000000000000",
            "or rdx, rcx",
            "mov [rax], rdx",
            "inc rcx",
            "cmp rcx, 17",
            "jne 2b",
            "mov dword ptr [{p}], 1",
            "mov rcx, 1",
            "3:",
            "mov rax, rsp",
            "lea rdx, [rcx*8]",
            "sub rax, rdx",
            "mov rdx, [rax]",
            "mov [{o} + rcx*8 - 8], rdx",
            "inc rcx",
            "cmp rcx, 17",
            "jne 3b",
            p = in(reg) page, o = in(reg) out.as_mut_ptr(),
            out("rax") _, out("rcx") _, out("rdx") _,
        );
        RemoveVectoredExceptionHandler(h);
    }
    for (i, v) in out.iter().enumerate() {
        assert_eq!(*v, 0x5a5a_0000_0000_0000 | (i as u64 + 1), "red zone slot rsp-{} overwritten", 8 * (i + 1));
    }
}

#[test]
fn gs_reads_pthread_key_slot() {
    let _s = SERIAL.lock().unwrap();
    // Key 384 as the runtime takes it: create keys up to it.
    let mut keys = Vec::new();
    let mut want = None;
    for _ in 0..512 {
        let mut k: libc::pthread_key_t = 0;
        if unsafe { libc::pthread_key_create(&mut k, None) } != 0 {
            break;
        }
        if k == 384 {
            want = Some(k);
            break;
        }
        if k > 384 {
            break;
        }
        keys.push(k);
    }
    for k in keys {
        unsafe { libc::pthread_key_delete(k) };
    }
    let k = want.expect("pthread key 384 free");
    unsafe { libc::pthread_setspecific(k, 0x1122_3344_5566_7788u64 as *const c_void) };
    let v: u64;
    unsafe { std::arch::asm!("mov {}, qword ptr gs:[0xc00]", out(reg) v, options(nostack, readonly)) };
    assert_eq!(v, 0x1122_3344_5566_7788);
    // And on another thread its own value.
    std::thread::spawn(move || {
        unsafe { libc::pthread_setspecific(k, 0x99u64 as *const c_void) };
        let v: u64;
        unsafe { std::arch::asm!("mov {}, qword ptr gs:[0xc00]", out(reg) v, options(nostack, readonly)) };
        assert_eq!(v, 0x99);
    })
    .join()
    .unwrap();
}
