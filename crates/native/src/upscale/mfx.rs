//! MetalFX's temporal upscaler, macOS's in FSR's place (FSR's loader is a Windows library): the
//! evaluation recorded by vkmtl (crates/vkmtl/src/mfx.m) into the executor's command buffer.
//! The same inputs as FSR's (`Eval`): HDR colour, inverted depth, motion vectors in render
//! pixels from the current frame to the previous one.

use super::Eval;
use ash::vk;
use ash::vk::Handle;

#[repr(C)]
struct MfxEval {
    color: u64,
    depth: u64,
    motion: u64,
    output: u64,
    exposure: u64,
    rw: u32,
    rh: u32,
    jx: f32,
    jy: f32,
    mvx: f32,
    mvy: f32,
    reset: u32,
    depth_reversed: u32,
    reactive: u64,
}

unsafe extern "C" {
    fn vkm_mfx_temporal(cb: u64, e: *const MfxEval) -> i32;
}

/// The jitter's signs (`DS_MFX_JIT=xy`, each `+` or `-`: `-+` negates x): MetalFX takes the
/// projection's offset, the image's shift as drawn negated by default.
fn jitter_signs() -> (f32, f32) {
    static S: std::sync::OnceLock<(f32, f32)> = std::sync::OnceLock::new();
    *S.get_or_init(|| {
        let v = std::env::var("DS_MFX_JIT").unwrap_or_else(|_| "--".into());
        let b = v.as_bytes();
        let s = |i: usize| if b.get(i) == Some(&b'+') { 1.0 } else { -1.0 };
        (s(0), s(1))
    })
}

/// Records MetalFX's evaluation of `e` into `cmd`.
pub fn record(cmd: vk::CommandBuffer, e: &Eval) -> Result<(), String> {
    let (sx, sy) = jitter_signs();
    let m = MfxEval {
        color: e.color.image.as_raw(),
        depth: e.depth.image.as_raw(),
        motion: e.motion.image.as_raw(),
        output: e.output.image.as_raw(),
        exposure: e.exposure.as_ref().map_or(0, |x| x.image.as_raw()),
        rw: e.render.0,
        rh: e.render.1,
        jx: sx * e.jitter.0,
        jy: sy * e.jitter.1,
        mvx: e.mv_scale.0,
        mvy: e.mv_scale.1,
        reset: e.reset as u32,
        depth_reversed: 1,
        reactive: e.reactive.as_ref().map_or(0, |x| x.image.as_raw()),
    };
    // SAFETY: the images are this device's (vkmtl's), alive while the command buffer records.
    match unsafe { vkm_mfx_temporal(cmd.as_raw(), &m) } {
        0 => Ok(()),
        _ => Err("MetalFX could not evaluate these images (vkmtl's log says why)".into()),
    }
}

// ---- Frame interpolation (crates/vkmtl/src/fg.m) ----

#[repr(C)]
struct FgStage {
    depth: u64,
    motion: u64,
    rw: u32,
    rh: u32,
    jx: f32,
    jy: f32,
    mvx: f32,
    mvy: f32,
    near: f32,
    far: f32,
    fovy: f32,
    reset: u32,
    frame: u64,
}

unsafe extern "C" {
    fn vkm_fg_stage(cb: u64, s: *const FgStage) -> i32;
    fn vkm_fg_frame(cb: u64, frame: u64, hudless: u64, shown: u64, dt: f32, x: u32, y: u32, w: u32, h: u32) -> i32;
}

/// Frame `frame`'s depth and motion vectors kept for the picture made between it and the last one.
pub fn fg_stage(cmd: vk::CommandBuffer, frame: u64, v: &super::dlss::View, depth: vk::Image, motion: vk::Image) -> bool {
    let (sx, sy) = jitter_signs();
    let s = FgStage {
        depth: depth.as_raw(),
        motion: motion.as_raw(),
        rw: v.render.0,
        rh: v.render.1,
        jx: sx * v.jitter.0,
        jy: sy * v.jitter.1,
        mvx: v.mv_scale.0,
        mvy: v.mv_scale.1,
        near: v.near,
        far: v.far,
        fovy: v.fov_y,
        reset: v.reset as u32,
        frame,
    };
    // SAFETY: the images are this device's (vkmtl's), alive while the command buffer records.
    unsafe { vkm_fg_stage(cmd.as_raw(), &s) == 0 }
}

/// The picture between the last one and frame `frame`'s (`shown` as the window gets it, `hudless`
/// without its HUD; the scene in the rectangle `r` of both) recorded, for the present that follows.
pub fn fg_frame(cmd: vk::CommandBuffer, frame: u64, hudless: vk::Image, shown: vk::Image, dt: f32, r: (u32, u32, u32, u32)) -> bool {
    // SAFETY: as above, in the presenter's command buffer.
    unsafe { vkm_fg_frame(cmd.as_raw(), frame, hudless.as_raw(), shown.as_raw(), dt, r.0, r.1, r.2, r.3) == 1 }
}
