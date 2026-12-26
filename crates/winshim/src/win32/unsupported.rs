//! Win32 functions with no macOS counterpart the port needs: each fails the way Windows reports
//! "not available", so the port's own fallbacks run (diagnostics off, devices absent).

use std::ffi::c_void;

const INVALID: *mut c_void = usize::MAX as *mut c_void;

macro_rules! fail {
    ($ret:expr; $($name:ident($($a:ident: $t:ty),*) -> $r:ty;)*) => {
        $(
            #[unsafe(no_mangle)]
            pub unsafe extern "C" fn $name($(_: $t),*) -> $r { $ret as $r }
        )*
    };
}

// Process and thread lists (diagnostics).
fail!(INVALID;
    CreateToolhelp32Snapshot(a: u32, b: u32) -> *mut c_void;
    SetupDiGetClassDevsW(a: *const c_void, b: *const u16, c: *mut c_void, d: u32) -> *mut c_void;
);
fail!(0;
    Thread32First(a: *mut c_void, b: *mut c_void) -> i32;
    Thread32Next(a: *mut c_void, b: *mut c_void) -> i32;
    Process32FirstW(a: *mut c_void, b: *mut c_void) -> i32;
    Process32NextW(a: *mut c_void, b: *mut c_void) -> i32;
    OpenProcess(a: u32, b: i32, c: u32) -> usize;
    QueryFullProcessImageNameW(a: *mut c_void, b: u32, c: *mut u16, d: *mut u32) -> i32;
    GetThreadContext(a: *mut c_void, b: *mut c_void) -> i32;
    SetThreadContext(a: *mut c_void, b: *const c_void) -> i32;
    ReadProcessMemory(a: *mut c_void, b: *const c_void, c: *mut c_void, d: usize, e: *mut usize) -> i32;
    RtlLookupFunctionEntry(a: u64, b: *mut u64, c: *mut c_void) -> usize;
    RtlVirtualUnwind(a: u32, b: u64, c: u64, d: *const c_void, e: *mut c_void, f: *mut *mut c_void, g: *mut u64, h: *mut c_void) -> usize;
    SymInitializeW(a: *mut c_void, b: *const u16, c: i32) -> i32;
    SymSetOptions(a: u32) -> u32;
    SymFromAddrW(a: *mut c_void, b: u64, c: *mut u64, d: *mut c_void) -> i32;
    SymGetLineFromAddrW64(a: *mut c_void, b: u64, c: *mut u32, d: *mut c_void) -> i32;
    // Working-set statistics (diagnostics).
    K32QueryWorkingSet(a: *mut c_void, b: *mut c_void, c: u32) -> i32;
    QueryWorkingSetEx(a: *mut c_void, b: *mut c_void, c: u32) -> i32;
    K32GetWsChangesEx(a: *mut c_void, b: *mut c_void, c: *mut u32) -> i32;
    K32InitializeProcessForWsWatch(a: *mut c_void) -> i32;
    GetThreadDescription(a: *mut c_void, b: *mut *mut u16) -> i32;
    // Clipboard.
    OpenClipboard(a: *mut c_void) -> i32;
    CloseClipboard() -> i32;
    GetClipboardData(a: u32) -> usize;
    GlobalLock(a: *mut c_void) -> usize;
    GlobalUnlock(a: *mut c_void) -> i32;
    // HID through SetupAPI (the DualSense comes through GameController.framework later).
    SetupDiEnumDeviceInterfaces(a: *mut c_void, b: *const c_void, c: *const c_void, d: u32, e: *mut c_void) -> i32;
    SetupDiGetDeviceInterfaceDetailW(a: *mut c_void, b: *const c_void, c: *mut c_void, d: u32, e: *mut u32, f: *mut c_void) -> i32;
    SetupDiDestroyDeviceInfoList(a: *mut c_void) -> i32;
    HidD_GetAttributes(a: *mut c_void, b: *mut c_void) -> u8;
    HidD_GetPreparsedData(a: *mut c_void, b: *mut isize) -> u8;
    HidD_FreePreparsedData(a: isize) -> u8;
    HidD_GetProductString(a: *mut c_void, b: *mut c_void, c: u32) -> u8;
    HidD_GetFeature(a: *mut c_void, b: *mut c_void, c: u32) -> u8;
    HidP_GetCaps(a: isize, b: *mut c_void) -> i32;
    GetKeyState(a: i32) -> i16;
);
// Working set trims: accepted.
fail!(1;
    EmptyWorkingSet(a: *mut c_void) -> i32;
    K32EmptyWorkingSet(a: *mut c_void) -> i32;
);
// NTSTATUS / PDH / XInput errors.
fail!(0xC000_0002u32;
    NtQuerySystemInformation(a: u32, b: *mut c_void, c: u32, d: *mut u32) -> u32;
    D3DKMTOpenAdapterFromHdc(a: *mut c_void) -> u32;
    D3DKMTWaitForVerticalBlankEvent(a: *const c_void) -> u32;
    D3DKMTCloseAdapter(a: *const c_void) -> u32;
    PdhOpenQueryW(a: *const u16, b: usize, c: *mut isize) -> u32;
    PdhAddEnglishCounterW(a: isize, b: *const u16, c: usize, d: *mut isize) -> u32;
    PdhCollectQueryData(a: isize) -> u32;
    PdhGetFormattedCounterArrayW(a: isize, b: u32, c: *mut u32, d: *mut u32, e: *mut c_void) -> u32;
);
// XInputGetState / XInputSetState: macwin.m (the GameController framework).

#[unsafe(no_mangle)]
pub unsafe extern "C" fn HidD_GetHidGuid(g: *mut [u8; 16]) {
    unsafe { *g = [0; 16] };
}

// GDI text rendering (the port's text boxes, performance HUD and button prompts draw text into a
// DIB): no device context, which every caller takes as "no text" until a CoreText path exists.
fail!(0;
    CreateCompatibleDC(a: *mut c_void) -> *mut c_void;
);
// (The rest of GDI's text and drawing, and display device contexts (the display clock's): each
// fails, as without a device context. Their arguments are not read: on x86-64 the caller owns
// them.)
fail!(0;
    CreateDCW() -> usize;
    CreateFontW() -> usize;
    CreateSolidBrush() -> usize;
    DeleteDC() -> usize;
    DrawTextW() -> usize;
    FillRect() -> usize;
    FrameRect() -> usize;
    GdiFlush() -> usize;
    GetTextExtentPoint32W() -> usize;
    GetTextMetricsW() -> usize;
    SelectObject() -> usize;
    SetBkMode() -> usize;
    SetTextColor() -> usize;
    TextOutW() -> usize;
);

unsafe extern "C" {
    fn backtrace(array: *mut *mut c_void, size: i32) -> i32;
}

/// The calling thread's frames (libSystem's walk of the frame pointers: takes no memory), `skip` of the innermost left out.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn RtlCaptureStackBackTrace(skip: u32, count: u32, out: *mut *mut c_void, _hash: *mut u32) -> u16 {
    let mut all = [std::ptr::null_mut::<c_void>(); 64];
    // (This function's own frame is the first.)
    let skip = skip as usize + 1;
    let want = (skip + count as usize).min(all.len());
    let n = unsafe { backtrace(all.as_mut_ptr(), want as i32) }.max(0) as usize;
    let got = n.saturating_sub(skip);
    for (k, f) in all[skip.min(n)..n].iter().enumerate() {
        unsafe { *out.add(k) = *f };
    }
    got as u16
}
