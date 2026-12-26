//! The game's window on macOS (user32's window functions): the window is Cocoa's (`macwin`, set
//! up by the runtime), not one of these. Messages posted to it go to the hook the runtime gives
//! (`set_window_hooks`: its window procedure, on the main thread); its client area is the hook's
//! size; placing, showing, cursors and raw input are no-ops that report success, the creation
//! and message-loop functions report failure (the runtime does not use them on macOS).

use std::ffi::c_void;
use std::sync::OnceLock;

struct Hooks {
    post: fn(isize, u32, usize, isize),
    client: fn() -> (u32, u32),
}

static HOOKS: OnceLock<Hooks> = OnceLock::new();

/// The runtime's window: where posted messages go, and its client size in pixels.
pub fn set_window_hooks(post: fn(isize, u32, usize, isize), client: fn() -> (u32, u32)) {
    let _ = HOOKS.set(Hooks { post, client });
}

#[repr(C)]
pub struct Rect {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn PostMessageW(hwnd: *mut c_void, msg: u32, wp: usize, lp: isize) -> i32 {
    match HOOKS.get() {
        Some(h) => {
            (h.post)(hwnd as isize, msg, wp, lp);
            1
        }
        None => 0,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetClientRect(_hwnd: *mut c_void, r: *mut Rect) -> i32 {
    let (w, h) = HOOKS.get().map_or((1280, 720), |h| (h.client)());
    if r.is_null() {
        return 0;
    }
    unsafe { *r = Rect { left: 0, top: 0, right: w as i32, bottom: h as i32 } };
    1
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn GetWindowRect(hwnd: *mut c_void, r: *mut Rect) -> i32 {
    unsafe { GetClientRect(hwnd, r) }
}

macro_rules! ret {
    ($v:expr; $($name:ident($($t:ty),*) -> $r:ty;)*) => {
        $(
            #[unsafe(no_mangle)]
            pub unsafe extern "C" fn $name($(_: $t),*) -> $r { $v as $r }
        )*
    };
}

// Success, nothing done.
ret!(1;
    ClientToScreen(*mut c_void, *mut c_void) -> i32;
    ClipCursor(*const c_void) -> i32;
    SetWindowPos(*mut c_void, *mut c_void, i32, i32, i32, i32, u32) -> i32;
    ShowWindow(*mut c_void, i32) -> i32;
    ShowWindowAsync(*mut c_void, i32) -> i32;
    SetWindowPlacement(*mut c_void, *const c_void) -> i32;
    AdjustWindowRect(*mut c_void, u32, i32) -> i32;
    AdjustWindowRectExForDpi(*mut c_void, u32, i32, u32, u32) -> i32;
    RegisterRawInputDevices(*const c_void, u32, u32) -> i32;
    LoadCursorW(*mut c_void, *const u16) -> *mut c_void;
    LoadIconW(*mut c_void, *const u16) -> *mut c_void;
);
ret!(96;
    GetDpiForWindow(*mut c_void) -> u32;
);
// Failure, or nothing there.
ret!(0;
    DefWindowProcW(*mut c_void, u32, usize, isize) -> isize;
    SetCursor(*mut c_void) -> *mut c_void;
    GetWindowPlacement(*mut c_void, *mut c_void) -> i32;
    SetWindowLongPtrW(*mut c_void, i32, isize) -> isize;
    GetWindowLongW(*mut c_void, i32) -> i32;
    // (No version resources on macOS: Streamline's files are not there.)
    GetFileVersionInfoSizeW(*const u16, *mut u32) -> u32;
    GetFileVersionInfoW(*const u16, u32, u32, *mut c_void) -> i32;
    VerQueryValueW(*const c_void, *const u16, *mut *mut c_void, *mut u32) -> i32;
    CreateWindowExW(u32, *const u16, *const u16, u32, i32, i32, i32, i32, *mut c_void, *mut c_void, *mut c_void, *const c_void) -> *mut c_void;
    RegisterClassExW(*const c_void) -> u16;
    GetMessageW(*mut c_void, *mut c_void, u32, u32) -> i32;
    TranslateMessage(*const c_void) -> i32;
    DispatchMessageW(*const c_void) -> isize;
    CreateBitmap(i32, i32, u32, u32, *const c_void) -> *mut c_void;
    CreateDIBSection(*mut c_void, *const c_void, u32, *mut *mut c_void, *mut c_void, u32) -> *mut c_void;
    CreateIconIndirect(*const c_void) -> *mut c_void;
    DeleteObject(*mut c_void) -> i32;
);
ret!(u32::MAX;
    GetRawInputData(*mut c_void, u32, *mut c_void, *mut u32, u32) -> u32;
);
