//! The macOS bring-up's Windows layer (the macOS notes, F1).
//!
//! - [`os::windows`]: `std::os::windows` on Windows; look-alikes elsewhere (wide strings, positioned
//!   file reads), so code written against it builds unchanged.
//! - `win32` (not Windows): definitions of the Win32 functions `windows-sys` declares without a
//!   library off Windows. Simple ones are implemented on POSIX/Mach; the rest stop the process with
//!   their name (`stubs`), which says what is still to port.

pub mod os;

#[cfg(not(windows))]
pub mod win32;
