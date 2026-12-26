//! The game's window on macOS: Cocoa runs on the process's main thread (`run`), the game on a
//! thread of its own; the window (`open`) is a view backed by a CAMetalLayer, which vkmtl's
//! surface takes as the window's handle. Its input arrives as the Win32 messages the runtime's
//! window procedure already handles (`Handlers::msg`), and the mouse's motion and buttons as raw
//! input does on Windows (`Handlers::raw`).
#![cfg(target_os = "macos")]

use std::ffi::{c_char, c_void};

/// Where the window's events go (called on the main thread).
pub struct Handlers {
    /// A Win32 window message: WM_KEYDOWN, WM_SIZE, WM_ACTIVATE, WM_CLOSE, WM_LBUTTONDOWN, ...
    pub msg: fn(u32, usize, isize),
    /// The mouse's motion in points, the buttons pressed and released (bit 0 left, 1 right,
    /// 2 middle, 3 and 4 the side buttons), the wheel in WHEEL_DELTA units.
    pub raw: fn(i32, i32, u32, u32, i32),
}

static HANDLERS: std::sync::OnceLock<Handlers> = std::sync::OnceLock::new();

extern "C" fn on_msg(m: u32, wp: usize, lp: isize) {
    if let Some(h) = HANDLERS.get() {
        (h.msg)(m, wp, lp);
    }
}

extern "C" fn on_raw(dx: i32, dy: i32, down: u32, up: u32, wheel: i32) {
    if let Some(h) = HANDLERS.get() {
        (h.raw)(dx, dy, down, up, wheel);
    }
}

extern "C" fn body(arg: *mut c_void) {
    let f: fn() = unsafe { std::mem::transmute(arg) };
    f();
}

unsafe extern "C" {
    fn dsmw_run(body: extern "C" fn(*mut c_void), arg: *mut c_void, stack: usize) -> !;
    fn dsmw_open(title: *const c_char, w: u32, h: u32, msg: extern "C" fn(u32, usize, isize), raw: extern "C" fn(i32, i32, u32, u32, i32), out_w: *mut u32, out_h: *mut u32) -> *mut c_void;
    fn dsmw_icon(png: *const u8, n: usize);
    fn dsmw_capture(on: bool);
    fn dsmw_post(m: u32, wp: usize, lp: isize);
    fn dsmw_set_title(title: *const c_char);
    fn dsmw_progress(text: *const c_char, frac: f64);
    fn macwin_lightbar(rgb: u32);
    fn macwin_trigger(side: u32, v: u32);
    fn macwin_haptic_wave(lr: *const f32, n: u32) -> i32;
}

/// The light bar's colour on every controller that has one.
pub fn lightbar(rgb: [u8; 3]) {
    unsafe { macwin_lightbar(u32::from_be_bytes([0, rgb[0], rgb[1], rgb[2]])) }
}

/// The resistance of a DualSense's trigger (`side` 0: L2, 1: R2) in libScePad's terms: mode 0 none,
/// 1 feedback (start, strength), 2 weapon (start, end, strength), 3 vibration (start, strength, Hz).
pub fn trigger(side: u32, mode: u8, p: [u8; 3]) {
    unsafe { macwin_trigger(side, u32::from_be_bytes([mode, p[0], p[1], p[2]])) }
}

/// A grain of the title's haptic waveform (left, right, at 48 kHz) to a DualSense's actuators over USB
/// (`DS_HAPTICS=wave`); false: no such pad, or not asked for.
pub fn haptic_wave(lr: &[f32]) -> bool {
    unsafe { macwin_haptic_wave(lr.as_ptr(), (lr.len() / 2) as u32) != 0 }
}

/// Runs `f` on a thread of its own (a stack of `stack` bytes) while the main thread runs Cocoa;
/// the process ends when `f` returns.
pub fn run(f: fn(), stack: usize) -> ! {
    unsafe { dsmw_run(body, f as *mut c_void, stack) }
}

/// The Dock's icon from a PNG file's bytes.
pub fn icon(png: &[u8]) {
    unsafe { dsmw_icon(png.as_ptr(), png.len()) }
}

/// Opens the window with a client area of `w`x`h` points: its CAMetalLayer, and the client size in
/// pixels.
pub fn open(title: &str, w: u32, h: u32, handlers: Handlers) -> Result<(*mut c_void, u32, u32), String> {
    let _ = HANDLERS.set(handlers);
    let t = std::ffi::CString::new(title).unwrap_or_default();
    let (mut pw, mut ph) = (0u32, 0u32);
    let layer = unsafe { dsmw_open(t.as_ptr(), w, h, on_msg, on_raw, &mut pw, &mut ph) };
    if layer.is_null() { Err("the window could not be made".into()) } else { Ok((layer, pw, ph)) }
}

/// The cursor hidden and held (the mouse's motion still reported), or given back.
pub fn capture(on: bool) {
    unsafe { dsmw_capture(on) }
}

/// The shader preparation's progress over the picture (`frac` 0..1; negative: taken away).
pub fn progress(text: &str, frac: f64) {
    let t = std::ffi::CString::new(text).unwrap_or_default();
    unsafe { dsmw_progress(t.as_ptr(), frac) }
}

pub fn set_title(title: &str) {
    let t = std::ffi::CString::new(title).unwrap_or_default();
    unsafe { dsmw_set_title(t.as_ptr()) }
}

/// A message posted to the window (`PostMessageW`): `Handlers::msg` takes it on the main thread.
pub fn post(m: u32, wp: usize, lp: isize) {
    unsafe { dsmw_post(m, wp, lp) }
}
