//! vkmtl: the Vulkan subset Regaliant's native renderer uses, on Metal 4 (docs/macos/METAL.md,
//! F2c). `entry()` is an `ash::Entry` over its entry points, in the place of the loader's.
#![cfg(target_os = "macos")]

// (The SPIR-V to MSL shim the sources call, linked from `msl`.)
use msl as _;

unsafe extern "system" {
    fn vkm_GetInstanceProcAddr(instance: ash::vk::Instance, name: *const std::ffi::c_char) -> ash::vk::PFN_vkVoidFunction;
}

unsafe extern "C" {
    fn vkm_prepare_library(device: u64, code: *const u32, words: usize, flags: u32) -> std::ffi::c_int;
    fn vkm_set_log(f: Option<extern "C" fn(*const std::ffi::c_char)>);
    fn vkm_set_cache_dir(dir: *const std::ffi::c_char, tag: *const std::ffi::c_char);
    fn vkm_set_fatal(f: Option<extern "C" fn(*const std::ffi::c_char)>);
    fn vkm_refused_ms() -> f64;
    fn vkm_small_mac() -> bool;
    fn vkm_memory_resident(dv: u64, mem: u64, on: bool);
    fn ds_msl_build() -> u64;
    fn vkm_refused_count() -> u64;
    fn vkm_save_caches();
    fn vkm_end(ms: u32);
    fn vkm_set_pipe_barriers(on: std::ffi::c_int);
    fn vkm_set_alt(on: std::ffi::c_int);
    fn vkm_set_phase(p: std::ffi::c_int);
    fn vkm_sublog_note(what: std::ffi::c_int, a: u64, b: u64);
    fn vkm_alias_window(lo: u64, hi: u64, base: u64);
    fn vkm_alias_commit(a: u64, n: u64) -> u64;
    fn vkm_alias_gone(a: u64, n: u64);
    fn vkm_alias_off(g: u64);
    fn vkm_alias_seq(g: u64) -> u32;
    fn vkm_alias_look(g: u64) -> u32;
    fn vkm_alias_times(g: u64, out: *mut u64);
    fn vkm_alias_holes(out: *mut u32);
    fn vkm_alias_drop(g: *const u64, seq: *const u32, n: u32, trap: bool) -> u32;
    fn vkm_alias_given(g: u64, n: u64) -> bool;
    fn vkm_alias_blank(g: u64, n: u64) -> bool;
    fn vkm_alias_taken(a: u64, n: u64) -> u32;
    fn vkm_alias_gave(out: *mut u64);
    fn vkm_alias_freed(a: u64, n: u64, flips: u64);
    fn vkm_alias_rest(trap: bool, flips: u64);
    fn vkm_alias_silent() -> u32;
    fn vkm_alias_has(g: u64) -> bool;
    fn vkm_alias_warm_guest(g: u64, n: u64);
    fn vkm_alias_stats(out: *mut u64);
    fn vkm_alias_place(g: u64) -> u32;
    fn vkm_alias_pieces(out: *mut u32);
    fn vkm_alias_census(out: *mut [u32; 5]);
    fn vkm_alias_census_who(who: extern "C" fn(u64) -> u8, out: *mut [u64; 6]);
    fn vkm_alias_story(g: u64, slot: *mut u64, came: *mut f64, gone: *mut f64, before: *mut u64, pages: *mut u32) -> bool;
}

/// What the shared memory knows of the block at `g`, for a crash's report.
pub fn alias_story(g: u64) -> Option<String> {
    let (mut slot, mut came, mut gone, mut before, mut pages) = (0, 0.0, 0.0, 0, 0);
    if !unsafe { vkm_alias_story(g, &mut slot, &mut came, &mut gone, &mut before, &mut pages) } {
        return None;
    }
    Some(format!("shared block: place {slot}, pages {pages:#x}, committed {came:.2} s ago, given back {gone:.2} s ago, its place {}", if before != 0 { format!("{before:#x}'s before") } else { "new".into() }))
}

/// The guest's memory in [lo, hi) as the GPU's own from here on (`alias.m`).
pub fn alias_window(lo: u64, hi: u64, mirror_base: u64) {
    unsafe { vkm_alias_window(lo, hi, mirror_base) }
}
pub fn alias_commit(a: u64, n: u64) -> bool {
    unsafe { vkm_alias_commit(a, n) == 0 }
}
/// Whether the block at `g` has the heaps' memory (memory committed past the hooks has not: the
/// game's own image, loaded before them).
pub fn alias_has(g: u64) -> bool {
    unsafe { vkm_alias_has(g) }
}
/// The block at `g` keeps a mirror of its own (before the mirror binds it).
pub fn alias_off(g: u64) {
    unsafe { vkm_alias_off(g) }
}
pub fn alias_seq(g: u64) -> u32 {
    unsafe { vkm_alias_seq(g) }
}
/// What the shared heaps hold, MiB (diagnosis): `vkm_alias_holes`.
pub fn alias_holes() -> [u32; 6] {
    let mut o = [0; 6];
    unsafe { vkm_alias_holes(o.as_mut_ptr()) };
    o
}
pub fn alias_times(g: u64) -> [u64; 4] {
    let mut o = [0; 4];
    unsafe { vkm_alias_times(g, o.as_mut_ptr()) };
    o
}
/// The block at `g` (diagnosis): `vkm_alias_look`.
pub fn alias_look(g: u64) -> u32 {
    unsafe { vkm_alias_look(g) }
}
/// Blocks (guest address, their `alias_seq` when last looked at) given up: `vkm_alias_drop`.
pub fn alias_drop(b: &[(u64, u32)], trap: bool) -> u32 {
    let (g, s): (Vec<u64>, Vec<u32>) = b.iter().copied().unzip();
    unsafe { vkm_alias_drop(g.as_ptr(), s.as_ptr(), g.len() as u32, trap) }
}
pub fn alias_taken(a: u64, n: u64) -> u32 {
    unsafe { vkm_alias_taken(a, n) }
}
pub fn alias_given(g: u64, n: u64) -> bool {
    unsafe { vkm_alias_given(g, n) }
}
/// Whether the title's bytes there are not all in memory (given up, or free pages of its): `vkm_alias_blank`.
pub fn alias_blank(g: u64, n: u64) -> bool {
    unsafe { vkm_alias_blank(g, n) }
}
/// The title put [a, a + n) on its list of free pages: `vkm_alias_freed`.
pub fn alias_freed(a: u64, n: u64, flips: u64) {
    unsafe { vkm_alias_freed(a, n, flips) }
}
/// The memory of those freed a while ago given back: `vkm_alias_rest`.
pub fn alias_rest(trap: bool, flips: u64) {
    unsafe { vkm_alias_rest(trap, flips) }
}
/// Pages given up that hold bytes: `vkm_alias_silent`.
pub fn alias_silent() -> u32 {
    unsafe { vkm_alias_silent() }
}
pub fn alias_gave() -> [u64; 8] {
    let mut o = [0; 8];
    unsafe { vkm_alias_gave(o.as_mut_ptr()) };
    o
}
pub fn alias_gone(a: u64, n: u64) {
    unsafe { vkm_alias_gone(a, n) }
}
/// Blocks (64 KiB) with a place, blocks refused, heaps (32 MiB) made, heaps resident, blocks the mirror
/// bound before the title committed them.
pub fn alias_stats() -> [u64; 9] {
    let mut o = [0; 9];
    unsafe { vkm_alias_stats(o.as_mut_ptr()) };
    o
}

/// The title's committed memory by the guest's addresses: MiB of the pieces of 1, 2 and 4 MiB with
/// anything committed, and of the blocks committed.
pub fn alias_pieces() -> [u32; 4] {
    let mut o = [0; 4];
    unsafe { vkm_alias_pieces(o.as_mut_ptr()) };
    o
}
/// [g, g + n) of the game's memory is about to be read: its packed pages brought back by several threads meanwhile.
pub fn alias_warm(g: u64, n: u64) {
    unsafe { vkm_alias_warm_guest(g, n) }
}

/// The place (64 KiB) of the block at `g` in the shared heaps, from 1 on; 0: none.
pub fn alias_place(g: u64) -> u32 {
    unsafe { vkm_alias_place(g) }
}
/// The title's committed memory by its allocators (diagnosis, seconds long), in host pages: committed, in RAM, in the
/// compressor, all zero of these two, untouched, in heaps the GPU has resident.
pub fn alias_census_who(who: extern "C" fn(u64) -> u8) -> Vec<[u64; 6]> {
    let mut o = vec![[0; 6]; 256];
    unsafe { vkm_alias_census_who(who, o.as_mut_ptr()) };
    o
}
/// What the title's committed memory holds (diagnosis, seconds long): for the blocks in heaps the GPU
/// has not resident, resident but never bound, bound: MiB committed, of zero pages, of zero blocks,
/// percent a sample of the others packs to, MiB nothing touched yet.
pub fn alias_census() -> [[u32; 5]; 3] {
    let mut o = [[0; 5]; 3];
    unsafe { vkm_alias_census(o.as_mut_ptr()) };
    o
}

/// `DS_MSL_RECT` (`vkm.h`).
const MSL_RECT: u32 = 2;

static LOG: std::sync::OnceLock<fn(&str)> = std::sync::OnceLock::new();

extern "C" fn log_line(s: *const std::ffi::c_char) {
    let s = unsafe { std::ffi::CStr::from_ptr(s) }.to_string_lossy();
    match LOG.get() {
        Some(f) => f(&s),
        None => eprintln!("{s}"),
    }
}

/// Where vkmtl's lines go (stderr until set).
pub fn set_log(f: fn(&str)) {
    let _ = LOG.set(f);
}

/// A line of the host's own about this layer, where its lines go.
pub fn say(s: &str) {
    match LOG.get() {
        Some(f) => f(s),
        None => eprintln!("{s}"),
    }
}

static FATAL: std::sync::OnceLock<fn(&str)> = std::sync::OnceLock::new();

extern "C" fn fatal_line(s: *const std::ffi::c_char) {
    if let Some(f) = FATAL.get() {
        f(&unsafe { std::ffi::CStr::from_ptr(s) }.to_string_lossy());
    }
}

/// Who writes down why the game ends, when the layer ends it (`sync.m`'s `oom_note`).
pub fn set_fatal(f: fn(&str)) {
    let _ = FATAL.set(f);
    unsafe { vkm_set_fatal(Some(fatal_line)) };
}

/// A Mac with less than 32 GB (`alias.m`).
/// Device memory (`VkDevice`, `VkDeviceMemory`) in the residency set or out of it: `vkm_memory_resident`.
pub fn memory_resident(dv: u64, mem: u64, on: bool) {
    unsafe { vkm_memory_resident(dv, mem, on) }
}
pub fn small_mac() -> bool {
    unsafe { vkm_small_mac() }
}

/// What the kept names of the programs' libraries go with (`cache.m`, `names-<this>-<env>.map`): a build that writes the
/// programs' texts by other sources starts them anew.
pub fn names_form() -> u64 {
    let src: u64 = env!("VKM_TEXT_SRC").parse().unwrap_or(0);
    unsafe { ds_msl_build() }.wrapping_mul(3) ^ src
}

/// The submissions the GPU had no memory for so far, and the ms since the last (None: none yet).
pub fn refused() -> (u64, Option<f64>) {
    let ms = unsafe { vkm_refused_ms() };
    (unsafe { vkm_refused_count() }, (ms >= 0.0).then_some(ms))
}

/// The pipeline archive written now (the session's end).
pub fn save_caches() {
    unsafe { vkm_save_caches() };
}

/// The process ends now: no more work goes to the GPU, its queues get up to `ms` to finish. A
/// thread that submits after this does not come back.
pub fn end(ms: u32) {
    unsafe { vkm_end(ms) };
}

/// A stage's library put into the metallib store (`desc.m`): whether it was made now (false: kept
/// already), None where it failed. `rect`: a rect list's vertex stage.
pub fn prepare_library(device: u64, spirv: &[u32], rect: bool) -> Option<bool> {
    match unsafe { vkm_prepare_library(device, spirv.as_ptr(), spirv.len(), if rect { MSL_RECT } else { 0 }) } {
        1 => Some(false),
        2 => Some(true),
        _ => None,
    }
}

/// The folder of the MSL kept across runs (`cache.m`); none until set (the first set stays).
/// `tag`: the SPIR-V's translator: the MSL kept from another's is dropped.
pub fn set_cache_dir(dir: &std::path::Path, tag: &str) {
    use std::os::unix::ffi::OsStrExt;
    if let (Ok(c), Ok(t)) = (std::ffi::CString::new(dir.as_os_str().as_bytes()), std::ffi::CString::new(tag)) {
        unsafe { vkm_set_cache_dir(c.as_ptr(), t.as_ptr()) };
    }
}

/// The entry: vkmtl's `vkGetInstanceProcAddr`, no loader.
pub fn entry() -> ash::Entry {
    unsafe { vkm_set_log(Some(log_line)) };
    let sf = ash::StaticFn { get_instance_proc_addr: vkm_GetInstanceProcAddr };
    unsafe { ash::Entry::from_static_fn(sf) }
}

/// A line of the runtime's own in `VKM_SUBLOG` (diagnosis).
pub fn sublog_note(what: u8, a: u64, b: u64) {
    unsafe { vkm_sublog_note(what as std::ffi::c_int, a, b) }
}

/// The frame's phase (`native set alt 3`): the submissions made from here on are noted with it.
pub fn set_phase(p: u8) {
    unsafe { vkm_set_phase(p as std::ffi::c_int) }
}

/// The programs' other texts (`VKM_ALT_DIR`, diagnosis) in their place: 0 never, 1 always, 2 every other frame, 3 in phase 1.
pub fn set_alt(on: u8) {
    unsafe { vkm_set_alt(on as std::ffi::c_int) }
}

/// vkmtl's barrier at each compute pipeline change on or off (`VKM_BAR_PIPE` in the env wins).
pub fn set_pipe_barriers(on: bool) {
    unsafe { vkm_set_pipe_barriers(on as std::ffi::c_int) }
}
