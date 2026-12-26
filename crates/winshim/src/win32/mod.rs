//! Win32 functions on POSIX/Mach for the macOS bring-up. `windows-sys` declares them without a
//! library off Windows; the definitions here resolve them. Calling conventions: `extern "system"`
//! is the C convention on x86-64 macOS, so these are `extern "C"`.

#![allow(non_snake_case, clippy::missing_safety_doc)]

pub mod display;
pub mod handles;
pub mod mem;
pub mod misc;
pub mod stubs;
pub mod sync;
pub mod timefs;
pub mod unsupported;
pub mod veh;
pub mod window;

use std::cell::Cell;

thread_local! {
    static LAST_ERROR: Cell<u32> = const { Cell::new(0) };
}

pub(crate) fn set_last_error(e: u32) {
    LAST_ERROR.with(|c| c.set(e));
}

#[unsafe(no_mangle)]
pub extern "C" fn GetLastError() -> u32 {
    LAST_ERROR.with(|c| c.get())
}

/// A Win32 function with no macOS implementation yet was called: its name, then the process stops.
#[cold]
pub fn missing(name: &str) -> ! {
    use std::io::Write;
    let _ = writeln!(std::io::stderr(), "winshim: Win32 {name} is not implemented on macOS yet (the macOS notes F1)");
    let bt = std::backtrace::Backtrace::force_capture().to_string();
    let frames: Vec<&str> = bt.lines().filter(|l| l.contains("dsport::") || l.contains("native::") || l.contains("dsconfig::")).take(12).collect();
    let _ = writeln!(std::io::stderr(), "{}", frames.join("\n"));
    if let Ok(p) = std::env::var("DS_WINSHIM_LOG") {
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(p) {
            let _ = writeln!(f, "missing {name}");
        }
    }
    std::process::abort();
}

/// Wide (UTF-16, NUL-terminated) string to a Rust string.
pub(crate) unsafe fn wstr(p: *const u16) -> Option<String> {
    if p.is_null() {
        return None;
    }
    let mut n = 0;
    unsafe {
        while *p.add(n) != 0 {
            n += 1;
        }
        Some(String::from_utf16_lossy(std::slice::from_raw_parts(p, n)))
    }
}

pub(crate) const ERROR_INVALID_HANDLE: u32 = 6;
pub(crate) const ERROR_NOT_ENOUGH_MEMORY: u32 = 8;
pub(crate) const ERROR_INVALID_PARAMETER: u32 = 87;
pub(crate) const ERROR_INVALID_ADDRESS: u32 = 487;
pub(crate) const ERROR_FILE_NOT_FOUND: u32 = 2;
pub(crate) const ERROR_ALREADY_EXISTS: u32 = 183;
pub(crate) const ERROR_ENVVAR_NOT_FOUND: u32 = 203;
pub(crate) const ERROR_NOT_SUPPORTED: u32 = 50;
