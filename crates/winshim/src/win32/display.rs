//! Displays: one monitor, the main display as CoreGraphics reports it (its current mode in
//! pixels and refresh rate). DisplayConfig (HDR, friendly names) and mode changes are not
//! available: the callers then take SDR at 80 nits and keep the current mode.

use windows_sys::Win32::Foundation::{LPARAM, RECT};
use windows_sys::Win32::Graphics::Gdi::{DEVMODEW, HDC, HMONITOR, MONITORENUMPROC, MONITORINFO, MONITORINFOEXW};

const MAIN_MONITOR: HMONITOR = 1 as HMONITOR;
const ERROR_NOT_SUPPORTED: i32 = 50;
const ENUM_CURRENT_SETTINGS: u32 = 0xFFFF_FFFF;
const ENUM_REGISTRY_SETTINGS: u32 = 0xFFFF_FFFE;
const DISP_CHANGE_BADMODE: i32 = -2;

#[allow(non_camel_case_types)]
type CGDirectDisplayID = u32;
#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGMainDisplayID() -> CGDirectDisplayID;
    fn CGDisplayCopyDisplayMode(d: CGDirectDisplayID) -> *mut core::ffi::c_void;
    fn CGDisplayModeGetPixelWidth(m: *mut core::ffi::c_void) -> usize;
    fn CGDisplayModeGetPixelHeight(m: *mut core::ffi::c_void) -> usize;
    fn CGDisplayModeGetRefreshRate(m: *mut core::ffi::c_void) -> f64;
    fn CGDisplayModeRelease(m: *mut core::ffi::c_void);
}

/// The main display's current mode: (width, height, Hz) in pixels. 1920x1080 at 60 Hz without a display.
pub fn main_mode() -> (u32, u32, u32) {
    unsafe {
        let m = CGDisplayCopyDisplayMode(CGMainDisplayID());
        if m.is_null() {
            return (1920, 1080, 60);
        }
        let w = CGDisplayModeGetPixelWidth(m) as u32;
        let h = CGDisplayModeGetPixelHeight(m) as u32;
        let hz = CGDisplayModeGetRefreshRate(m).round() as u32;
        CGDisplayModeRelease(m);
        (w.max(640), h.max(480), if hz > 1 { hz } else { 60 })
    }
}

fn rect() -> RECT {
    let (w, h, _) = main_mode();
    RECT { left: 0, top: 0, right: w as i32, bottom: h as i32 }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn EnumDisplayMonitors(_dc: HDC, _clip: *const RECT, f: MONITORENUMPROC, data: LPARAM) -> i32 {
    let mut r = rect();
    if let Some(f) = f {
        unsafe { f(MAIN_MONITOR, core::ptr::null_mut(), &mut r, data) };
    }
    1
}

#[unsafe(no_mangle)]
pub extern "C" fn MonitorFromWindow(_w: *mut core::ffi::c_void, _flags: u32) -> HMONITOR {
    MAIN_MONITOR
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetMonitorInfoW(h: HMONITOR, mi: *mut MONITORINFO) -> i32 {
    if h != MAIN_MONITOR || mi.is_null() {
        return 0;
    }
    let r = rect();
    unsafe {
        (*mi).rcMonitor = r;
        (*mi).rcWork = r;
        (*mi).dwFlags = 1; // MONITORINFOF_PRIMARY
        if (*mi).cbSize as usize >= core::mem::size_of::<MONITORINFOEXW>() {
            let ex = mi as *mut MONITORINFOEXW;
            let name: Vec<u16> = "\\\\.\\DISPLAY1".encode_utf16().collect();
            let mut dev = [0u16; 32];
            dev[..name.len()].copy_from_slice(&name);
            (*ex).szDevice = dev;
        }
    }
    1
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn EnumDisplaySettingsExW(_dev: *const u16, i: u32, dm: *mut DEVMODEW, _flags: u32) -> i32 {
    // One mode: the current one (index 0, current and registry settings).
    if dm.is_null() || !(i == 0 || i == ENUM_CURRENT_SETTINGS || i == ENUM_REGISTRY_SETTINGS) {
        return 0;
    }
    let (w, h, hz) = main_mode();
    unsafe {
        (*dm).dmPelsWidth = w;
        (*dm).dmPelsHeight = h;
        (*dm).dmDisplayFrequency = hz;
        (*dm).dmBitsPerPel = 32;
        (*dm).Anonymous2.dmDisplayFlags = 0;
        (*dm).dmFields = 0x0004_0000 | 0x0008_0000 | 0x0010_0000 | 0x0040_0000; // BITSPERPEL|PELSWIDTH|PELSHEIGHT|DISPLAYFREQUENCY
    }
    1
}

#[unsafe(no_mangle)]
pub extern "C" fn ChangeDisplaySettingsExW(_dev: *const u16, _dm: *const DEVMODEW, _h: *mut core::ffi::c_void, _flags: u32, _p: *const core::ffi::c_void) -> i32 {
    DISP_CHANGE_BADMODE
}

#[unsafe(no_mangle)]
pub extern "C" fn GetDisplayConfigBufferSizes(_flags: u32, np: *mut u32, nm: *mut u32) -> i32 {
    unsafe {
        if !np.is_null() { *np = 0; }
        if !nm.is_null() { *nm = 0; }
    }
    ERROR_NOT_SUPPORTED
}

#[unsafe(no_mangle)]
pub extern "C" fn QueryDisplayConfig() -> i32 {
    ERROR_NOT_SUPPORTED
}

#[unsafe(no_mangle)]
pub extern "C" fn DisplayConfigGetDeviceInfo() -> i32 {
    ERROR_NOT_SUPPORTED
}
