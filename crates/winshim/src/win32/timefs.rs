//! Calendar time (FILETIME/SYSTEMTIME, the local time zone), disk space, power status and
//! RtlCaptureContext.

use std::ffi::c_void;

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct SystemTime {
    year: u16,
    month: u16,
    day_of_week: u16,
    day: u16,
    hour: u16,
    minute: u16,
    second: u16,
    ms: u16,
}

/// 100 ns intervals between 1601-01-01 and 1970-01-01.
const EPOCH_DIFF: u64 = 116_444_736_000_000_000;

fn tm_to_st(tm: &libc::tm, ms: u16) -> SystemTime {
    SystemTime { year: (tm.tm_year + 1900) as u16, month: (tm.tm_mon + 1) as u16, day_of_week: tm.tm_wday as u16, day: tm.tm_mday as u16, hour: tm.tm_hour as u16, minute: tm.tm_min as u16, second: tm.tm_sec as u16, ms }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn FileTimeToSystemTime(ft: *const u64, st: *mut SystemTime) -> i32 {
    unsafe {
        let t = (*ft).wrapping_sub(EPOCH_DIFF);
        let secs = (t / 10_000_000) as libc::time_t;
        let ms = ((t % 10_000_000) / 10_000) as u16;
        let mut tm: libc::tm = std::mem::zeroed();
        if libc::gmtime_r(&secs, &mut tm).is_null() {
            return 0;
        }
        *st = tm_to_st(&tm, ms);
    }
    1
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn SystemTimeToFileTime(st: *const SystemTime, ft: *mut u64) -> i32 {
    unsafe {
        let s = *st;
        let mut tm: libc::tm = std::mem::zeroed();
        tm.tm_year = s.year as i32 - 1900;
        tm.tm_mon = s.month as i32 - 1;
        tm.tm_mday = s.day as i32;
        tm.tm_hour = s.hour as i32;
        tm.tm_min = s.minute as i32;
        tm.tm_sec = s.second as i32;
        let secs = libc::timegm(&mut tm);
        if secs == -1 && s.year != 1969 {
            return 0;
        }
        *ft = (secs as i64 * 10_000_000 + s.ms as i64 * 10_000) as u64 + EPOCH_DIFF;
    }
    1
}

/// The local time of `utc` (the zone argument must be NULL: the system's zone).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn SystemTimeToTzSpecificLocalTime(_tz: *const c_void, utc: *const SystemTime, local: *mut SystemTime) -> i32 {
    unsafe {
        let mut ft = 0u64;
        if SystemTimeToFileTime(utc, &mut ft) == 0 {
            return 0;
        }
        let secs = ((ft - EPOCH_DIFF) / 10_000_000) as libc::time_t;
        let mut tm: libc::tm = std::mem::zeroed();
        if libc::localtime_r(&secs, &mut tm).is_null() {
            return 0;
        }
        *local = tm_to_st(&tm, (*utc).ms);
    }
    1
}

/// Only the bias (UTC = local + bias, minutes) is filled: the current offset, DST included;
/// TIME_ZONE_ID_UNKNOWN (no separate daylight rules).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetTimeZoneInformation(tzi: *mut u8) -> u32 {
    unsafe {
        std::ptr::write_bytes(tzi, 0, 172);
        let now = libc::time(std::ptr::null_mut());
        let mut tm: libc::tm = std::mem::zeroed();
        libc::localtime_r(&now, &mut tm);
        *(tzi as *mut i32) = -(tm.tm_gmtoff / 60) as i32;
    }
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetDiskFreeSpaceExW(path: *const u16, avail: *mut u64, total: *mut u64, free: *mut u64) -> i32 {
    let p = unsafe { super::wstr(path) }.unwrap_or_else(|| ".".into());
    let Ok(c) = std::ffi::CString::new(p) else { return 0 };
    unsafe {
        let mut s: libc::statfs = std::mem::zeroed();
        if libc::statfs(c.as_ptr(), &mut s) != 0 {
            return 0;
        }
        let b = s.f_bsize as u64;
        if !avail.is_null() {
            *avail = s.f_bavail as u64 * b;
        }
        if !total.is_null() {
            *total = s.f_blocks as u64 * b;
        }
        if !free.is_null() {
            *free = s.f_bfree as u64 * b;
        }
    }
    1
}

/// On AC power, no battery reported (a laptop's state comes later).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetSystemPowerStatus(s: *mut u8) -> i32 {
    unsafe {
        *s = 1; // ACLineStatus: online
        *s.add(1) = 128; // BatteryFlag: no battery
        *s.add(2) = 255; // BatteryLifePercent: unknown
        *s.add(3) = 0;
        *(s.add(4) as *mut u32) = u32::MAX;
        *(s.add(8) as *mut u32) = u32::MAX;
    }
    1
}

// RtlCaptureContext(CONTEXT* rdi): the caller's registers as they are at the call (RSP after
// the return, RIP the return address). CONTEXT offsets: ContextFlags 0x30, EFlags 0x44,
// Rax 0x78 .. R15 0xF0, Rip 0xF8.
/// The native arm64 process (F4): nothing to unwind with x86-64 tables; an empty CONTEXT (RIP 0
/// ends every walk at once).
#[cfg(target_arch = "aarch64")]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RtlCaptureContext(ctx: *mut c_void) {
    unsafe { std::ptr::write_bytes(ctx as *mut u8, 0, 0x4d0) };
}

#[cfg(target_arch = "x86_64")]
#[unsafe(naked)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RtlCaptureContext(_ctx: *mut c_void) {
    core::arch::naked_asm!(
        "mov dword ptr [rdi + 0x30], 0x10000B",
        "mov [rdi + 0x78], rax",
        "mov [rdi + 0x80], rcx",
        "mov [rdi + 0x88], rdx",
        "mov [rdi + 0x90], rbx",
        "lea rax, [rsp + 8]",
        "mov [rdi + 0x98], rax",
        "mov [rdi + 0xA0], rbp",
        "mov [rdi + 0xA8], rsi",
        "mov [rdi + 0xB0], rdi",
        "mov [rdi + 0xB8], r8",
        "mov [rdi + 0xC0], r9",
        "mov [rdi + 0xC8], r10",
        "mov [rdi + 0xD0], r11",
        "mov [rdi + 0xD8], r12",
        "mov [rdi + 0xE0], r13",
        "mov [rdi + 0xE8], r14",
        "mov [rdi + 0xF0], r15",
        "mov rax, [rsp]",
        "mov [rdi + 0xF8], rax",
        "pushfq",
        "pop rax",
        "mov [rdi + 0x44], eax",
        "mov rax, [rdi + 0x78]",
        "ret",
    );
}
