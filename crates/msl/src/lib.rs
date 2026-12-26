//! The native renderer's programs for Metal (docs/macos/METAL.md, F2b): SPIR-V from
//! `rdna::translate::native` translated to MSL by SPIRV-Cross with the port's binding model.
//!
//! Buffer indices of the translated functions (mirrored in `src/shim.cpp`):
//! set 0 binding b at [`set0_buffer`], push constants at [`PUSH_BUFFER`], the heap's sampled
//! views, storage views and samplers as device argument buffers (arrays of 8-byte resource ids
//! from offset 0) at [`HEAP_SAMPLED_BUFFER`], [`HEAP_STORAGE_BUFFER`], [`HEAP_SAMPLERS_BUFFER`].

use std::ffi::{c_char, c_int, CStr, CString};

pub const PUSH_BUFFER: u32 = 27;
pub const HEAP_SAMPLED_BUFFER: u32 = 28;
pub const HEAP_STORAGE_BUFFER: u32 = 29;
pub const HEAP_SAMPLERS_BUFFER: u32 = 30;

/// The buffer index of set 0's binding `b`.
pub fn set0_buffer(b: u32) -> Option<u32> {
    match b {
        0..=23 => Some(b),
        32..=34 => Some(24 + b - 32),
        _ => None,
    }
}

/// MSL 4.0 (`vertex_value`) instead of 3.2.
pub const V4: u32 = 1;
/// The vertex stage of a rect-list draw: each rectangle drawn as two triangles, 6 vertices for
/// the title's 3 (Metal has no geometry stage). The draw: triangles, vertex start 2x the title's
/// first vertex (a multiple of 3) and 2x its vertex count.
pub const RECT: u32 = 2;
/// Vertex stage: position y negated (Vulkan's viewport convention on Metal).
pub const FLIP_Y: u32 = 4;
/// Vertex stage of a point-list pipeline: the point size written.
pub const POINTS: u32 = 8;

unsafe extern "C" {
    fn ds_spv_to_msl(words: *const u32, n: usize, flags: u32, out: *mut *mut c_char, err: *mut *mut c_char) -> c_int;
    fn ds_msl_free(p: *mut c_char);
}

fn take(p: *mut c_char) -> String {
    if p.is_null() {
        return String::new();
    }
    let s = unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned();
    unsafe { ds_msl_free(p) };
    s
}

/// MSL source of a module (its entry point is `main0`).
pub fn to_msl(words: &[u32], flags: u32) -> Result<String, String> {
    let (mut out, mut err) = (std::ptr::null_mut(), std::ptr::null_mut());
    let rc = unsafe { ds_spv_to_msl(words.as_ptr(), words.len(), flags, &mut out, &mut err) };
    let (out, err) = (take(out), take(err));
    if rc == 0 {
        Ok(out)
    } else {
        Err(err)
    }
}

#[cfg(target_os = "macos")]
unsafe extern "C" {
    fn ds_mtl_compile(src: *const c_char, v4: c_int, fast: c_int, err: *mut *mut c_char) -> c_int;
}

/// Compiles MSL with the system's Metal device (the batch check).
#[cfg(target_os = "macos")]
pub fn metal_compile(src: &str, v4: bool, fast: bool) -> Result<(), String> {
    let c = CString::new(src).map_err(|_| "NUL in source".to_string())?;
    let mut err = std::ptr::null_mut();
    let rc = unsafe { ds_mtl_compile(c.as_ptr(), v4 as c_int, fast as c_int, &mut err) };
    let msg = if err.is_null() {
        String::new()
    } else {
        let s = unsafe { CStr::from_ptr(err) }.to_string_lossy().into_owned();
        unsafe { libc_free(err.cast()) };
        s
    };
    if rc == 0 {
        Ok(())
    } else {
        Err(msg)
    }
}

#[cfg(target_os = "macos")]
unsafe extern "C" {
    #[link_name = "free"]
    fn libc_free(p: *mut std::ffi::c_void);
}
