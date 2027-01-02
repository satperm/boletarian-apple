//! Native textures (NATIVE-DESIGN.md 7n; the user's direction of 2026-12-04 night): in alone
//! mode the executor fills its textures from guest memory itself, where the title's GPU reads
//! them, and follows the title's writes to them through the write tracker and the write watch:
//! no texel comes from main's texture cache or main's device. Before, each texture was an image
//! over main's memory of it, which main uploaded again in place on its own device unordered with
//! the executor's reads, or a copy filled and refilled from main's cache; and every image the GPU
//! writes (render targets, storage images, a temporal pass's history among them) was filled there
//! from guest memory's stale bytes at its first use, and again whenever an eviction made it anew
//! (the rainbow fault's suspect, NATIVE-FINDINGS.md 2026-12-04 night).
//!
//! - A texture (an image made to be sampled that the GPU does not write) is filled at its first
//!   use: the executor records its copy from the staging ring before the work that samples it,
//!   and the "native-fill" thread detiles the parts guest memory maps straight into the ring's
//!   bytes (on several threads when large), the others zeroed, while the executor goes on; the
//!   submission of that copy waits for them (`first_fill`, `::native::exec::host_writes`).
//! - Its memory is watched (a region of native's own write tracking, `super::watch`; main's
//!   tracking and caches are not made, NATIVE-DESIGN.md 7o): the title's CPU writes found in the
//!   write watch's marks, file reads into it, mapping changes and the executor's own write-backs. The
//!   "native-tex" thread checks the textures bound lately in turns, the new and streamed ones at
//!   every flip (`Job`): the written parts whose bytes changed (hashed) are detiled there and
//!   copied in at the executor's next flip (`apply`).
//! - An image the executor writes (a target, a storage image, a block feed) is its own from then
//!   on and never filled from guest memory again: made anew after an eviction it starts zeroed,
//!   as do images a storage T# the title registered writes at level 0, and depth images
//!   (`images::Reg::tex_new`).
//!
//! `DS_NATIVE_MAIN_TEX=1`: the old way, from main's cache, for an A/B.

use crate::gpu::desc::Tsharp;
use crate::gpu::images::ImageKey;
use crate::gpu::tiling;
use ::native::exec::{Exec, NImage};
use ash::vk;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};

/// `DS_NATIVE_MAIN_TEX=1`: alone mode's textures from main's texture cache, as before 2026-12-04 night.
pub fn main_tex() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var("DS_NATIVE_MAIN_TEX").ok().as_deref() == Some("1"))
}

/// Alone mode drawing every frame, its textures its own (this module).
pub fn on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        let on = super::exec::alone() && super::exec::continuous() && !main_tex();
        if on {
            crate::info!("native exec: native textures: the executor fills its textures from guest memory and follows the title's writes to them itself (DS_NATIVE_MAIN_TEX=1: from main's cache)");
        }
        on
    })
}

/// Counts since boot (`line`).
static STATS: [AtomicU64; 27] = [const { AtomicU64::new(0) }; 27];
const FILLS: usize = 0;
const FILL_BYTES: usize = 1;
const FILL_US: usize = 2;
const FILL_ZEROED: usize = 3;
const GPU_ZEROED: usize = 4;
const NOT_FILLED: usize = 5;
const CHECKS: usize = 6;
const READ_PARTS: usize = 7;
const CHANGED: usize = 8;
const AGAIN_BYTES: usize = 9;
const WORK_US: usize = 10;
const BUSY: usize = 11;
const APPLIED: usize = 12;
const APPLY_US: usize = 13;
const UNKNOWN: usize = 14;
const FILLER_US: usize = 15;
const LATE_UNMAPPED: usize = 16;
const FILLER_JOBS: usize = 17;
/// The bytes of the parts not mapped at a first fill (zeroed): mips the title has not streamed in.
const FILL_ZEROED_BYTES: usize = 18;
/// The bytes of such parts copied in later, once the title mapped them.
const ZEROED_IN_BYTES: usize = 19;
/// The parts not mapped at a first fill zeroed by the GPU, not staged (`gpu_zeros`).
const GPU_ZEROED_PARTS: usize = 20;
/// The first fills' takes of the write watch over their textures: time, those finding pages
/// written, and those pages.
const FILL_TAKE_US: usize = 21;
const FILL_TAKE_HIT: usize = 22;
const FILL_TAKE_PAGES: usize = 23;
/// The streamed chunks' marks taken ahead (`pre_take`): chunks, pages found written, their
/// thread's time.
const PRE_TAKES: usize = 24;
const PRE_PAGES: usize = 25;
const PRE_US: usize = 26;

/// `DS_NATIVE_PRE_TAKE=0`: a streamed chunk's write-watch marks left to the texture's first fill
/// (on the executor's thread) and its checks, as before 2026-12-07.
fn pre_take_on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var("DS_NATIVE_PRE_TAKE").ok().as_deref() != Some("0"))
}

/// `DS_NATIVE_TEX_TOLD=0`: a streamed chunk's copy not told to the textures over it, as before 2026-12-29.
fn told_on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var("DS_NATIVE_TEX_TOLD").ok().as_deref() != Some("0"))
}

/// The title's allocator of streamed textures ("VirtualMemoryGPU": 1 + its number; 0: not known yet, looked for at the
/// checks' report). Its streaming alone writes there, each copy told by its hook (`pre_take`), each commit by the memory
/// manager: 2-3 GB nothing else reads, taken out of the compressor of a 24 GB Mac again and again by our own whole reads.
/// So such a texture is read where told, and at every `STREAMED_EVERY`th check looked at in its points (block-compressed) or
/// read whole (the 80 stored shadow maps, 320 MiB, once read whole twice a second), as a net. The changes nobody told of, 3 in
/// 6,666 over 37 level loads, were told 0.4-2 s later: checks that read while the title was still copying (`untold`).
/// `DS_NATIVE_TEX_STREAMED=0`: looked at and read whole as any other, as before 2026-12-29; `audit`: so too, and what
/// nobody told logged.
static STREAMED_ID: AtomicU64 = AtomicU64::new(0);
const STREAMED_EVERY: u64 = 1024;

fn streamed_on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| told_on() && !matches!(std::env::var("DS_NATIVE_TEX_STREAMED").ok().as_deref(), Some("0") | Some("audit")))
}

pub fn streamed_id(base: u64) -> bool {
    let id = STREAMED_ID.load(Ordering::Relaxed);
    id != 0 && crate::engine::owner(base) as u64 + 1 == id
}

/// Changed parts by the title's allocator that owns the texture: [told by someone, found by looking only].
static FOUND: [[AtomicU64; 2]; 256] = [const { [const { AtomicU64::new(0) }; 2] }; 256];

/// A streamed texture's part found changed with nobody telling, and told of later: how long after (a check that read while the
/// title was still copying: its hook tells once the copy is whole).
fn untold(base: u64, part: usize, told: bool) {
    static OPEN: parking_lot::Mutex<Vec<(u64, usize, std::time::Instant)>> = parking_lot::Mutex::new(Vec::new());
    let mut o = OPEN.lock();
    if !told {
        o.push((base, part, std::time::Instant::now()));
        return;
    }
    if let Some(k) = o.iter().position(|e| e.0 == base && e.1 == part) {
        let e = o.swap_remove(k);
        crate::info!("native textures: the change nobody told of {base:#x}, part {part}, was told {:.0} ms later ({} open)", e.2.elapsed().as_secs_f64() * 1e3, o.len());
    }
}

fn found_line() -> String {
    let names = crate::engine::names();
    if let Some((&id, _)) = names.iter().find(|(_, n)| n.starts_with("VirtualMemoryGPU")) {
        STREAMED_ID.store(id as u64 + 1, Ordering::Relaxed);
    }
    let g = |i: usize, k: usize| FOUND[i][k].load(Ordering::Relaxed);
    let mut v: Vec<usize> = (0..256).filter(|&i| g(i, 0) + g(i, 1) > 0).collect();
    v.sort_by_key(|&i| std::cmp::Reverse(g(i, 0) + g(i, 1)));
    v.iter().map(|&i| format!("{} {}+{}", names.get(&(i as u8)).map_or("?", |s| s), g(i, 0), g(i, 1))).collect::<Vec<_>>().join(", ")
}

/// The title's streaming copied a texture chunk into guest [base, base + size)
/// (`engine::tex_chunk_hook`, on the title's thread right after the copy): the write watch's
/// marks over it taken on a thread of their own and the textures' regions over it told, so the
/// texture's first fill on the executor's thread finds them taken. Those takes reset ~550,000-
/// 600,000 pages a walk there, 141-161 ms, ~0.25 us a page (runs -191259, -191526). A write after
/// this take is marked as before, for the first fill's take or a check.
pub fn pre_take(base: u64, size: u64) {
    if size == 0 || !super::own() || !super::exec::alone() {
        return;
    }
    // (macOS has no write watch: the textures over the chunk are told here, or a check finds it only at its turn.)
    if told_on() {
        super::watch::host_write_end(base, size);
    }
    if once_on() && ::native::gpu::guest_given(base, size) && ONCE[5].fetch_add(1, Ordering::Relaxed) < 40 {
        crate::warn!("native textures: the title copied {size:#x} bytes to {base:#x}, memory given up and not committed anew");
    }
    if !pre_take_on() {
        return;
    }
    static TX: OnceLock<std::sync::mpsc::Sender<(u64, u64)>> = OnceLock::new();
    let tx = TX.get_or_init(|| {
        let (tx, rx) = std::sync::mpsc::channel::<(u64, u64)>();
        std::thread::Builder::new()
            .name("native-pretake".into())
            .spawn(move || {
                crate::thread::pin_native();
                let mut pages = Vec::new();
                while let Ok((a, n)) = rx.recv() {
                    let t0 = std::time::Instant::now();
                    pages.clear();
                    let _ = super::watch::take(a, n, &mut pages, None, 4);
                    add(PRE_TAKES, 1);
                    add(PRE_PAGES, pages.len() as u64);
                    add(PRE_US, t0.elapsed().as_micros() as u64);
                }
            })
            .expect("the streamed chunks' takes' thread");
        tx
    });
    let _ = tx.send((base, size));
}

/// The title's copies over textures since the last look: the texture's base, and what of its memory (`copied`).
static COPIED: parking_lot::Mutex<Vec<(u64, u64, u64)>> = parking_lot::Mutex::new(Vec::new());
/// Copies told of, their KiB, those over a texture, and the time taken (ns).
static COPIES: [AtomicU64; 4] = [const { AtomicU64::new(0) }; 4];

/// The title copied `n` bytes to `base` (its libc's memcpy, by the lifted library, on the title's thread right after the copy).
/// macOS has no write watch, so a texture whose memory got new bytes was found by looking: at most every 32nd flip, and until
/// then it was drawn with what lay there before. In 86 minutes of play on the M5 Pro 2,963 of 4,368 changed parts in the title's
/// graphics pages were found so. After a jump in 1-2 textures held another resource's bytes for 21 frames: walls in all the
/// rainbow's colours (2026-12-31). `DS_NATIVE_TEX_COPIED=0`: by looking alone, as before; `=1`: looked at from the next flip,
/// not filled again before the next draw (`Reg::tex_copied_now`): one frame of the rainbow was left so.
pub fn copied(base: u64, n: u64) {
    if copied_mode() == 0 {
        return;
    }
    let t0 = std::time::Instant::now();
    let mut at = Vec::new();
    super::watch::copied(base, n, &mut at);
    COPIES[0].fetch_add(1, Ordering::Relaxed);
    COPIES[1].fetch_add(n >> 10, Ordering::Relaxed);
    if !at.is_empty() {
        COPIES[2].fetch_add(1, Ordering::Relaxed);
        let mut g = COPIED.lock();
        for a in at {
            // (Neighbouring copies as one; past 4,096 the checks find them, as they did.)
            if let Some(e) = g.iter_mut().rev().take(16).find(|e| e.0 == a && base <= e.2 && e.1 <= base + n) {
                (e.1, e.2) = (e.1.min(base), e.2.max(base + n));
            } else if g.len() < 4096 {
                g.push((a, base, base + n));
            }
        }
        if copied_mode() == 2 {
            COPIED_NEW.store(true, Ordering::Release);
        }
    }
    COPIES[3].fetch_add(t0.elapsed().as_nanos() as u64, Ordering::Relaxed);
}

/// What `copied` noted since the last call: (base, from, to).
pub fn take_copied() -> Vec<(u64, u64, u64)> {
    let mut g = COPIED.lock();
    COPIED_NEW.store(false, Ordering::Relaxed);
    std::mem::take(&mut *g)
}

/// `copied` noted a base since `take_copied`: textures to fill again before the next draw or dispatch.
static COPIED_NEW: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
pub fn copied_new() -> bool {
    COPIED_NEW.load(Ordering::Relaxed)
}

/// 0, 1 or 2 (`copied`).
fn copied_mode() -> u8 {
    static MODE: OnceLock<u8> = OnceLock::new();
    *MODE.get_or_init(|| if !super::own() || !super::exec::alone() { 0 } else { match std::env::var("DS_NATIVE_TEX_COPIED").ok().as_deref() { Some("0") => 0, Some("1") => 1, _ => 2 } })
}

/// Textures filled again before a draw, and the time of it (ns), `Reg::tex_copied_now`.
pub static REFILLS: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];

/// `DS_NATIVE_FILL_GPU_ZEROS=0`: a first fill's parts not mapped staged as zeros, as before
/// 2026-12-06 night (for the A/B).
fn gpu_zeros() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var("DS_NATIVE_FILL_GPU_ZEROS").ok().as_deref() != Some("0"))
}

/// `DS_NATIVE_FILL_ASYNC=0`: first fills detiled on the executor's thread, as before 2026-12-06
/// (for the A/B).
fn fill_async() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var("DS_NATIVE_FILL_ASYNC").ok().as_deref() != Some("0"))
}

fn add(i: usize, n: u64) {
    STATS[i].fetch_add(n, Ordering::Relaxed);
}

/// The bytes of texture `n`'s parts its first fill zeroed, not mapped then (mips the title had
/// not streamed in; some copied in since): the images census.
pub fn zeroed_bytes(n: &NTex) -> u64 {
    n.zeroed.iter().map(|&p| n.plan.packed(p as usize)).sum()
}

/// An image made zeroed for the GPU's writes (`images::Reg::tex_new`).
pub fn note_gpu_zeroed() {
    add(GPU_ZEROED, 1);
}

/// A texture left zeroed: no layout for it, or no T# of it (`images::Reg::tex_new`).
pub fn note_not_filled() {
    add(NOT_FILLED, 1);
}

/// First fills, changed parts applied and GPU-zeroed images so far (`DS_NATIVE_FLIP_EVENTS`).
pub fn event_counts() -> [u64; 3] {
    [STATS[FILLS].load(Ordering::Relaxed), STATS[APPLIED].load(Ordering::Relaxed), STATS[GPU_ZEROED].load(Ordering::Relaxed)]
}

/// The counts, for the windows' reports.
pub fn line() -> String {
    let s: Vec<u64> = STATS.iter().map(|a| a.load(Ordering::Relaxed)).collect();
    let (hw, hw_ns) = ::native::exec::host_writes::waited();
    format!(
        "native textures: {} first fills ({} MiB, {:.0} ms on the executor's thread, its takes of the write watch {:.0} ms, {} of them finding {} pages written; the streamed chunks' marks taken ahead {} times, {} pages found written, {:.0} ms on their thread; {} pieces detiled by the fill thread, {:.0} ms, the submissions waiting for it {} times, {:.0} ms; {} parts not mapped zeroed ({} MiB, {} of them by the GPU, the rest sparse textures' left unbound), {} more found unmapped by the fill thread, {} MiB of them copied in once mapped), {} images made zeroed for the GPU's writes, {} textures not filled (no layout or T#); {} checks ({} where the write watch could not tell), {} parts read, {} changed ({} MiB detiled again; the checking thread {:.0} ms, {} batches put off while it was busy), {} copied in ({:.0} ms on the executor's thread)",
        s[FILLS],
        s[FILL_BYTES] >> 20,
        s[FILL_US] as f64 / 1e3,
        s[FILL_TAKE_US] as f64 / 1e3,
        s[FILL_TAKE_HIT],
        s[FILL_TAKE_PAGES],
        s[PRE_TAKES],
        s[PRE_PAGES],
        s[PRE_US] as f64 / 1e3,
        s[FILLER_JOBS],
        s[FILLER_US] as f64 / 1e3,
        hw,
        hw_ns as f64 / 1e6,
        s[FILL_ZEROED],
        s[FILL_ZEROED_BYTES] >> 20,
        s[GPU_ZEROED_PARTS],
        s[LATE_UNMAPPED],
        s[ZEROED_IN_BYTES] >> 20,
        s[GPU_ZEROED],
        s[NOT_FILLED],
        s[CHECKS],
        s[UNKNOWN],
        s[READ_PARTS],
        s[CHANGED],
        s[AGAIN_BYTES] >> 20,
        s[WORK_US] as f64 / 1e3,
        s[BUSY],
        s[APPLIED],
        s[APPLY_US] as f64 / 1e3
    )
}

/// A texture's generation (`NTex::generation`): a texture made anew gets another.
pub fn next_gen() -> u64 {
    static GEN: AtomicU64 = AtomicU64::new(1);
    GEN.fetch_add(1, Ordering::Relaxed)
}

/// A texture the executor fills from guest memory (`images::Reg::ntex`): the T# it was planned
/// by, its layout, its write tracker's region, its generation, the parts its first fill zeroed
/// (not mapped then).
pub struct NTex {
    pub raw: [u32; 8],
    pub plan: Arc<Plan>,
    pub region: u32,
    pub generation: u64,
    pub zeroed: Arc<Vec<u32>>,
}

enum Lay {
    D2(tiling::Layout),
    D3(tiling::Layout3d),
}

/// The layout of a texture's guest memory as the executor's image holds it: its parts (a level
/// of a layer, level-major; a volume is one) and where each lies there.
pub struct Plan {
    lay: Lay,
    elem: u64,
    block: bool,
    layers: u32,
    levels: u32,
    /// The first level its parts begin at (1 for a texture held without its top level,
    /// `native::exec::tex_less`).
    first: u32,
    /// The guest bytes it spans.
    pub size: u64,
}

impl Plan {
    /// The layout of the memory of `key` (the executor's image, with its layers and levels), by
    /// the swizzle mode and guest format of `t`, a T# of it.
    pub fn of(key: &ImageKey, t: &Tsharp) -> Result<Plan, String> {
        let el = crate::gpu::images::elem_log2(t.format).ok_or_else(|| format!("format {} of unknown element size", t.format))?;
        let block = (169..=182).contains(&t.format);
        if key.ty3d {
            if !tiling::is_thick_3d(t.sw_mode) || key.levels > 1 || block {
                return Err(format!("3D layout of swizzle mode {} with {} levels", t.sw_mode, key.levels));
            }
            let l = tiling::layout_3d(t.sw_mode, el, key.width, key.height, key.layers).ok_or_else(|| format!("3D swizzle mode {}", t.sw_mode))?;
            let size = l.size();
            return Ok(Plan { lay: Lay::D3(l), elem: 1 << el, block, layers: 1, levels: 1, first: 0, size });
        }
        let (layers, levels) = (key.layers.max(1), key.levels.max(1));
        let l = tiling::layout(t.sw_mode, el, key.width, key.height, levels, block).ok_or_else(|| format!("swizzle mode {}", t.sw_mode))?;
        let size = l.size(layers);
        Ok(Plan { lay: Lay::D2(l), elem: 1 << el, block, layers, levels, first: 0, size })
    }

    /// The same, its parts from level `first` on (a 2D texture's, below its last level).
    pub fn from_level(mut self, first: u32) -> Plan {
        if matches!(self.lay, Lay::D2(_)) && first < self.levels {
            self.first = first;
        }
        self
    }

    /// Part `i`'s level and layer, the image's.
    pub fn level_layer(&self, i: usize) -> (u32, u32) {
        let (m, l) = self.at(i);
        (m as u32, l)
    }

    /// Its parts.
    pub fn parts(&self) -> usize {
        (self.levels - self.first) as usize * self.layers as usize
    }

    /// Part `i`'s level and layer.
    fn at(&self, i: usize) -> (usize, u32) {
        (self.first as usize + i / self.layers as usize, (i % self.layers as usize) as u32)
    }

    /// Part `i`'s tiled bytes in guest memory: their offset from the base and length (a level in
    /// the mip tail: the tail's block, which the tail's levels share).
    /// The parts any of these ranges (from, to; guest addresses, the texture's at `base`) reaches.
    pub fn parts_in(&self, base: u64, at: &[(u64, u64)]) -> Vec<usize> {
        (0..self.parts()).filter(|&i| {
            let (o, l) = self.range(i);
            at.iter().any(|&(a, e)| a < base + o + l && base + o < e)
        }).collect()
    }

    pub fn range(&self, i: usize) -> (u64, u64) {
        match &self.lay {
            Lay::D3(l) => (0, l.size()),
            Lay::D2(l) => {
                let (mip, layer) = self.at(i);
                let m = &l.mips[mip];
                let start = layer as u64 * l.slice_size + if m.tail.is_some() { 0 } else { m.offset };
                (start, if m.tail.is_some() { 1u64 << l.block_log2 } else { m.pitch as u64 * m.padded_height as u64 * self.elem })
            }
        }
    }

    /// Part `i`'s detiled bytes.
    pub fn packed(&self, i: usize) -> u64 {
        match &self.lay {
            Lay::D3(l) => l.width as u64 * l.height as u64 * l.depth as u64 * self.elem,
            Lay::D2(l) => {
                let m = &l.mips[self.at(i).0];
                m.width as u64 * m.height as u64 * self.elem
            }
        }
    }

    /// Part `i`'s copy from `off` in a staging buffer.
    pub fn region(&self, i: usize, off: u64) -> vk::BufferImageCopy {
        match &self.lay {
            Lay::D3(l) => vk::BufferImageCopy::default()
                .buffer_offset(off)
                .image_subresource(vk::ImageSubresourceLayers { aspect_mask: vk::ImageAspectFlags::COLOR, mip_level: 0, base_array_layer: 0, layer_count: 1 })
                .image_extent(vk::Extent3D { width: l.width, height: l.height, depth: l.depth }),
            Lay::D2(l) => {
                let (mip, layer) = self.at(i);
                let m = &l.mips[mip];
                vk::BufferImageCopy::default()
                    .buffer_offset(off)
                    .buffer_row_length(if self.block { m.width * 4 } else { m.width })
                    .buffer_image_height(if self.block { m.height * 4 } else { m.height })
                    .image_subresource(vk::ImageSubresourceLayers { aspect_mask: vk::ImageAspectFlags::COLOR, mip_level: mip as u32, base_array_layer: layer, layer_count: 1 })
                    .image_extent(vk::Extent3D { width: m.texel_w, height: m.texel_h, depth: 1 })
            }
        }
    }

    /// Calls `f` with each element of part `i`: its offset from the base and its place in the packed part.
    fn each(&self, i: usize, mut f: impl FnMut(u64, usize)) {
        let Lay::D2(l) = &self.lay else { return };
        let (mip, layer) = self.at(i);
        let (w, h) = (l.mips[mip].width, l.mips[mip].height);
        for y in 0..h {
            for x in 0..w {
                f(l.offset(mip, layer, x, y), (y as usize * w as usize + x as usize) * self.elem as usize);
            }
        }
    }

    /// Of guest memory's `blocks` (64 KiB) of this texture at `base`, those an image of it gives back to the byte: what its
    /// texels do not cover (the mip tail's gaps, a level's padding) is zero there. Another texture of the same memory has
    /// bytes of its own in those gaps.
    fn whole_in_image(&self, base: u64, blocks: &mut Vec<(u64, u32)>) {
        const B: u64 = 64 << 10;
        if matches!(self.lay, Lay::D3(_)) {
            return blocks.clear();
        }
        let mut loose: std::collections::BTreeMap<u64, (u64, Vec<bool>)> = Default::default();
        for i in 0..self.parts() {
            let (o, l) = self.range(i);
            if self.packed(i) == l {
                continue;
            }
            let (_, v) = loose.entry(o).or_insert_with(|| (l, vec![false; (l / self.elem) as usize]));
            self.each(i, |at, _| {
                if let Some(x) = v.get_mut(((at - o) / self.elem) as usize) {
                    *x = true;
                }
            });
        }
        let n = blocks.len();
        blocks.retain(|&(g, _)| {
            loose.iter().all(|(&o, (l, v))| {
                let (a, e) = ((base + o).max(g), (base + o + l).min(g + B));
                a >= e || (a..e).step_by(self.elem as usize).all(|p| {
                    let k = ((p - base - o) / self.elem) as usize;
                    // SAFETY: a block `once_step` found mapped, read under the guest-reader lock its caller holds.
                    v[k] || (0..self.elem).all(|b| unsafe { std::ptr::read_volatile((p + b) as *const u8) } == 0)
                })
            })
        });
        RAW[3].fetch_add((n - blocks.len()) as u64, Ordering::Relaxed);
    }

    /// Part `i` detiled from `src` (guest memory from the texture's base) into `dst` (`packed`).
    fn detile(&self, src: &[u8], i: usize, dst: &mut [u8]) {
        match &self.lay {
            Lay::D3(l) => l.detile_into(src, dst),
            Lay::D2(l) => {
                let (mip, layer) = self.at(i);
                l.detile_into(src, mip, layer, dst)
            }
        }
    }
}

/// A piece of the staging ring at most (a part larger than it goes alone).
const PIECE: usize = 64 << 20;

/// Parts laid out from offset 0, each at a multiple of 16 bytes: (part, offset), and the bytes.
fn lay_out(plan: &Plan, parts: impl Iterator<Item = usize>) -> (Vec<(usize, usize)>, usize) {
    let mut v = Vec::new();
    let mut at = 0usize;
    for i in parts {
        v.push((i, at));
        at += (plan.packed(i) as usize).next_multiple_of(16);
    }
    (v, at)
}

/// Which of `parts` guest memory maps, by the mapping table, looked up before the guest-reader
/// lock (its holders must not take the table's): (the table's generation then, the whole span
/// mapped, each part mapped when not).
struct Table {
    g0: u64,
    whole: bool,
    parts: Vec<bool>,
}

fn map_table(base: u64, plan: &Plan, parts: &[usize]) -> Table {
    let g0 = crate::mem::MAP_GEN.load(Ordering::SeqCst);
    let whole = crate::gpu::cp::valid(base, plan.size) && crate::mem::host_readable(base, plan.size);
    let parts = if whole {
        Vec::new()
    } else {
        parts
            .iter()
            .map(|&i| {
                let (o, l) = plan.range(i);
                crate::gpu::cp::valid(base + o, l) && crate::mem::host_readable(base + o, l)
            })
            .collect()
    };
    Table { g0, whole, parts }
}

/// Whether guest memory maps all of a texture's span (`plan` of its memory at `base`): else some
/// of its parts are not mapped, mips the title has not streamed in (its image made sparse,
/// `images::Reg::make_new`).
pub fn whole_mapped(base: u64, plan: &Plan) -> bool {
    crate::gpu::cp::valid(base, plan.size) && crate::mem::host_readable(base, plan.size)
}

/// Under the guest-reader lock: whether each of `parts` is mapped, the table's answer while no
/// mapping changed since it was read, else the operating system's.
fn mapped_now(t: &Table, base: u64, plan: &Plan, parts: &[usize]) -> Vec<bool> {
    mapped_now_from(t, base, plan, parts, 0)
}

/// The guest blocks (64 KiB, by their number) all of whose bytes lie in parts of the texture at `base` mapped now.
pub fn whole_blocks(base: u64, plan: &Plan) -> Vec<u64> {
    const B: u64 = 64 << 10;
    let mut r: Vec<(u64, u64)> = (0..plan.parts()).map(|i| plan.range(i)).filter(|&(o, l)| crate::gpu::cp::valid(base + o, l) && crate::mem::host_readable(base + o, l)).collect();
    r.sort_unstable();
    let mut v = Vec::new();
    let mut k = 0;
    while k < r.len() {
        let (o, mut e) = (r[k].0, r[k].0 + r[k].1);
        while k + 1 < r.len() && r[k + 1].0 <= e {
            k += 1;
            e = e.max(r[k].0 + r[k].1);
        }
        k += 1;
        v.extend((base + o).div_ceil(B)..(base + e) / B);
    }
    v.sort_unstable();
    v.dedup();
    v
}

/// `mapped_now` for `parts`, those of the table's from its part `from` on.
fn mapped_now_from(t: &Table, base: u64, plan: &Plan, parts: &[usize], from: usize) -> Vec<bool> {
    let held = crate::mem::table_view_held(t.g0) || crate::mem::table_view_held_for(t.g0, base, base + plan.size);
    let whole = if held { t.whole } else { crate::gpu::cp::valid(base, plan.size) && crate::mem::os_readable(base, plan.size) };
    parts
        .iter()
        .enumerate()
        .map(|(k, &i)| {
            if whole {
                return true;
            }
            if held {
                return t.parts[from + k];
            }
            let (o, l) = plan.range(i);
            crate::gpu::cp::valid(base + o, l) && crate::mem::os_readable(base + o, l)
        })
        .collect()
}

/// `mem::READER_AT` while a texture reader holds the guest-reader lock.
struct ReaderAt;
impl ReaderAt {
    fn new(k: u32) -> ReaderAt {
        crate::mem::READER_AT.store(k, Ordering::Relaxed);
        ReaderAt
    }
}
impl Drop for ReaderAt {
    fn drop(&mut self) {
        crate::mem::READER_AT.store(0, Ordering::Relaxed);
    }
}

/// Diagnosis (`native cmpprog`, `images::Reg::cmp_guest`): `parts` of the texture at `base`
/// detiled from guest memory now, each `None` when it is not mapped.
pub fn guest_parts(base: u64, plan: &Plan, parts: &[usize]) -> Vec<Option<Vec<u8>>> {
    let t = map_table(base, plan, parts);
    let _readers = crate::mem::GUEST_READERS.read();
    let now = mapped_now(&t, base, plan, parts);
    parts
        .iter()
        .zip(now)
        .map(|(&i, m)| {
            if !m {
                return None;
            }
            let (o, l) = plan.range(i);
            // SAFETY: a part mapped now, under the guest-reader lock (as `filler`).
            let src = unsafe { std::slice::from_raw_parts(base as *const u8, (o + l) as usize) };
            let mut dst = vec![0u8; plan.packed(i) as usize];
            plan.detile(src, i, &mut dst);
            Some(dst)
        })
        .collect()
}

/// Parts `(i, offset)` detiled from `src` into `dst` at their offsets: those under 1 MiB on several
/// threads at once when they are many (the layouts split larger ones themselves).
fn detile_parts(plan: &Plan, src: &[u8], parts: &[(usize, usize)], dst: &mut [u8]) {
    let small = |i: usize| plan.packed(i) < 1 << 20;
    let small_bytes: u64 = parts.iter().filter(|p| small(p.0)).map(|p| plan.packed(p.0)).sum();
    let together = small_bytes >= 1 << 20;
    for &(i, off) in parts {
        if !together || !small(i) {
            let n = plan.packed(i) as usize;
            plan.detile(src, i, &mut dst[off..off + n]);
        }
    }
    if !together {
        return;
    }
    let threads = crate::gpu::pool::threads().max(1);
    let mut order: Vec<(usize, usize)> = parts.iter().copied().filter(|p| small(p.0)).collect();
    order.sort_by_key(|p| p.1);
    let mut jobs: Vec<Vec<(usize, &mut [u8])>> = (0..threads).map(|_| Vec::new()).collect();
    let mut rest: &mut [u8] = dst;
    let mut at = 0usize;
    for (k, &(i, off)) in order.iter().enumerate() {
        let n = plan.packed(i) as usize;
        let (_, tail) = std::mem::take(&mut rest).split_at_mut(off - at);
        let (mine, after) = tail.split_at_mut(n);
        rest = after;
        at = off + n;
        jobs[k % threads].push((i, mine));
    }
    let jobs: Vec<parking_lot::Mutex<Vec<(usize, &mut [u8])>>> = jobs.into_iter().map(parking_lot::Mutex::new).collect();
    crate::gpu::pool::for_each(jobs.len(), &|k| {
        for (i, out) in jobs[k].lock().iter_mut() {
            plan.detile(src, *i, out);
        }
    });
}

/// A part's hash: never hashed yet, not mapped, and zeroed by the first fill (not mapped then:
/// looked at by every check until it is).
const NONE: u64 = 0;
const UNMAPPED: u64 = 0x5555_5555_5555_5555;
const ZEROED: u64 = 0x3333_3333_3333_3333;

/// A hash of `n` guest bytes at `a` (four lanes of 64-bit words), never one of the marks above.
fn hash(a: u64, n: usize) -> u64 {
    hash_between(a, n, usize::MAX, || true).unwrap_or(UNMAPPED)
}

/// `hash`, `between` asked after every `piece` bytes (a multiple of 32) whether to go on (`None`: no).
fn hash_between(a: u64, n: usize, piece: usize, mut between: impl FnMut() -> bool) -> Option<u64> {
    let mut h = [0x243F_6A88_85A3_08D3u64, 0x1319_8A2E_0370_7344, 0xA409_3822_299F_31D0, 0x082E_FA98_EC4E_6C89];
    let p = a as *const u64;
    let words = n / 8;
    let mut i = 0;
    let mut stop = piece / 8;
    while i + 4 <= words {
        if i >= stop {
            if !between() {
                return None;
            }
            stop = i + piece / 8;
        }
        for (l, hl) in h.iter_mut().enumerate() {
            // SAFETY: inside the caller's mapped part, under the guest-reader lock.
            let x = unsafe { p.add(i + l).read_unaligned() };
            *hl = (*hl ^ x).wrapping_mul(0x9E37_79B9_7F4A_7C15).rotate_left(31);
        }
        i += 4;
    }
    let mut t = n as u64;
    for k in i * 8..n {
        // SAFETY: as above.
        t = t.rotate_left(8) ^ unsafe { *((a + k as u64) as *const u8) } as u64;
    }
    let v = h[0] ^ h[1].rotate_left(13) ^ h[2].rotate_left(29) ^ h[3].rotate_left(43) ^ t.wrapping_mul(0xC2B2_AE3D_27D4_EB4F);
    Some(if v == NONE || v == UNMAPPED || v == ZEROED { v ^ 1 } else { v })
}

/// Where nothing tells the title's own writes (macOS has no write watch), a texture's memory is
/// read whole again and again to find them: 5 GB a second in 1-1, which on a 24 GB Mac meant up to half as
/// many packed pages unpacked, and others packed for them (2026-12-26). The title writes a
/// block-compressed texture as a whole, never a piece of it, so one that did not change in
/// `CALM_AFTER` whole reads is looked at in a few points a part (`sample`) at the old pace, a point
/// that differs making its part read whole, and read whole itself ever more rarely (up to every
/// `CALM_MAX` checks). `DS_NATIVE_TEX_CALM=0`: whole at every eighth check, as before; `audit`
/// (diagnosis): so too, counting and logging the changes the points alone would have missed.
const CALM_AFTER: u32 = 8;
const CALM_MAX: u64 = 256;
/// A texture of another format could be written in pieces (letters, icons): only one whose first
/// level takes this much is calm, and for a shorter time. None of these was seen written so
/// (7 levels, the menus, 2026-12-26).
/// Depth never is: 1-1's 80 stored shadow maps change in places the points do not show.
const CALM_PLAIN: u64 = 4 << 20;
const CALM_MAX_PLAIN: u64 = 64;
/// A block compressed texture found the same by two whole reads `CALM_MAX` checks apart is read whole more and more
/// rarely, up to this many checks (about 70 s of frames). In 2,521 changes the points did not show, of two days of play
/// and tests, none came later than the tenth calm read; and each round of such reads took all the bound textures' guest
/// memory, 2-3 GB that nothing else touches, back out of the compressor of a Mac with 24 GB (2026-12-28).
/// `DS_NATIVE_TEX_CALM_MAX=256`: as before.
fn calm_most() -> u64 {
    static M: OnceLock<u64> = OnceLock::new();
    *M.get_or_init(|| std::env::var("DS_NATIVE_TEX_CALM_MAX").ok().and_then(|v| v.parse().ok()).unwrap_or(4096))
}

/// Checks until a texture's next whole read, after `calm` of them that found nothing.
fn next_after(calm: u32, block: bool) -> u64 {
    let n = 8u64 << (2 * calm.saturating_sub(CALM_AFTER)).min(16);
    if !block {
        n.min(CALM_MAX_PLAIN)
    } else if calm <= CALM_AFTER + 4 {
        n.min(CALM_MAX)
    } else {
        (CALM_MAX << (calm - CALM_AFTER - 4).min(16)).min(calm_most().max(CALM_MAX))
    }
}

fn calm_mode() -> u8 {
    static M: OnceLock<u8> = OnceLock::new();
    *M.get_or_init(|| match std::env::var("DS_NATIVE_TEX_CALM").ok().as_deref() {
        Some("0") => 0,
        Some("audit") => 2,
        _ => 1,
    })
}

/// A hash of a few points of the `n` guest bytes at `a`: eight of 512 bytes, or 32 of 128 bytes in a
/// small part (the small levels share one block, most of it empty).
fn sample(a: u64, n: usize) -> u64 {
    if n <= 1024 {
        return hash(a, n);
    }
    let (points, len) = if n <= 1 << 16 { (32, 128) } else { (8, 512) };
    (0..points).fold(n as u64, |h, k| h.rotate_left(17) ^ hash(a + ((n - len) * k / (points - 1)) as u64, len))
}

/// Bytes read whole by the checks, points' looks, parts they found changed, changes only a whole
/// read found (in `audit` mode, or by a calm texture's rare one), and the last report's time.
static WHOLE_BYTES: AtomicU64 = AtomicU64::new(0);
/// The same by why: [block compressed, depth, other from 4 MiB on, other] x [its turn, points, told].
static WHOLE_WHY: [AtomicU64; 12] = [const { AtomicU64::new(0) }; 12];
/// (`DS_NATIVE_TEX_MOST=1`, diagnosis: the bytes read whole of each texture, [its turn or points, told], and its parts changed.)
static MOST: parking_lot::Mutex<Option<std::collections::HashMap<u64, ([u64; 2], u64, String)>>> = parking_lot::Mutex::new(None);
fn most_on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("DS_NATIVE_TEX_MOST").is_some())
}
static LOOKS: AtomicU64 = AtomicU64::new(0);
static LOOK_HITS: AtomicU64 = AtomicU64::new(0);
static LOOK_MISSES: AtomicU64 = AtomicU64::new(0);

fn calm_report() {
    static LAST: parking_lot::Mutex<Option<(std::time::Instant, u64, u64)>> = parking_lot::Mutex::new(None);
    let mut l = LAST.lock();
    let now = std::time::Instant::now();
    let (b, us) = (WHOLE_BYTES.load(Ordering::Relaxed), STATS[WORK_US].load(Ordering::Relaxed));
    match *l {
        None => *l = Some((now, b, us)),
        Some((t, b0, us0)) if now - t >= std::time::Duration::from_secs(30) => {
            let s = (now - t).as_secs_f64();
            let why = |k: usize| [0, 1, 2].map(|w| WHOLE_WHY[k * 3 + w].load(Ordering::Relaxed) >> 20);
            crate::info!("native textures: checks: {:.0} MiB a second read whole, the thread {:.1} % busy; {} looks at points, {} parts changed there, {} changes only a whole read found", (b - b0) as f64 / 1048576.0 / s, (us - us0) as f64 / 1e4 / s, LOOKS.load(Ordering::Relaxed), LOOK_HITS.load(Ordering::Relaxed), LOOK_MISSES.load(Ordering::Relaxed));
            crate::info!("native textures: read whole since the start, MiB by why (its turn, points, told): block {:?}, depth {:?}, large {:?}, other {:?}", why(0), why(1), why(2), why(3));
            crate::info!("native textures: changed parts by allocator (told + found by looking): {}", found_line());
            let c = |k: usize| COPIES[k].load(Ordering::Relaxed);
            crate::info!("native textures: copies of the title's told of: {} of {} MiB, {} over a texture, {:.1} ms; filled again before a draw {} times, {:.1} ms", c(0), c(1) >> 10, c(2), c(3) as f64 / 1e6, REFILLS[0].load(Ordering::Relaxed), REFILLS[1].load(Ordering::Relaxed) as f64 / 1e6);
            if let Some(m) = MOST.lock().take() {
                let mut v: Vec<_> = m.into_iter().collect();
                v.sort_by_key(|(_, (b, ..))| std::cmp::Reverse(b[0] + b[1]));
                let t: Vec<String> = v.iter().take(12).map(|(a, (b, n, w))| format!("{a:#x} {w}: {}+{} MiB, {n} parts changed", b[0] >> 20, b[1] >> 20)).collect();
                crate::info!("native textures: read whole most since the last line (its turn + told), of {}: {}", v.len(), t.join("; "));
            }
            if once_on() {
                let g = ::native::gpu::guest_gave();
                let o = |k: usize| ONCE[k].load(Ordering::Relaxed);
                crate::info!("native textures: held once: {} MiB of the title's copies given up now, {} MiB so far ({} times a texture's); the GPU's mirror asked for {} such blocks; new images of them {}, without their bytes {}; images kept for them {} times; the title's copies into such memory {}", g[0] >> 4, g[1] >> 4, o(0), g[2], o(2), o(3), o(4), o(5));
                crate::info!("native textures: {}", raw_line());
            }
            if once_on() {
                let t = |k: usize| TAKEN[k].load(Ordering::Relaxed);
                crate::info!("native textures: pages the title handed out again: {} times, {} MiB of them given up before, {:.1} ms", t(0), t(1) >> 4, t(2) as f64 / 1e6);
            }
            let g = ::native::gpu::guest_gave();
            if g[4] != 0 {
                crate::info!("native textures: the title's shared heaps: {} without memory now, {} times let go, {} times back; pages the title freed and keeps mapped: {} MiB without memory now, {} MiB so far", g[3], g[4], g[5], g[6] >> 4, g[7] >> 4);
            }
            let (hw, hw_ns) = ::native::exec::host_writes::waited();
            let of = |k: usize| STATS[k].load(Ordering::Relaxed);
            crate::info!("native textures: first fills since the start: {} pieces, {} MiB, {:.0} ms of threads' time; submissions waited for them {} times, {:.0} ms", of(FILLER_JOBS), of(FILL_BYTES) >> 20, of(FILLER_US) as f64 / 1e3, hw, hw_ns as f64 / 1e6);
            *l = Some((now, b, us));
        }
        _ => {}
    }
}

/// The hashes of `parts` (`UNMAPPED` for those not mapped), on several threads when large.
fn hash_parts(base: u64, plan: &Plan, parts: &[usize], mapped: &[bool]) -> Vec<u64> {
    let out: Vec<AtomicU64> = parts.iter().map(|_| AtomicU64::new(UNMAPPED)).collect();
    let bytes: u64 = parts.iter().zip(mapped).filter(|(_, m)| **m).map(|(&i, _)| plan.range(i).1).sum();
    let one = |k: usize| {
        if mapped[k] {
            let (o, l) = plan.range(parts[k]);
            out[k].store(hash(base + o, l as usize), Ordering::Relaxed);
        }
    };
    if bytes >= 1 << 20 && parts.len() > 1 {
        crate::gpu::pool::for_each(parts.len(), &one);
    } else {
        (0..parts.len()).for_each(one);
    }
    out.into_iter().map(AtomicU64::into_inner).collect()
}

/// The guest-reader lock held for this many bytes read at most by the checks (`Held`): a job thread of
/// the title that gives memory back waits for it with the memory manager's lock in hand, and then so
/// does everything that maps memory: 24-45 ms of a frame on a 24 GB Mac, where a 64 MiB texture's pages
/// come out of the compressor as they are read (the M5 Pro, 2026-12-27). `DS_NATIVE_TEX_YIELD=0`: held for the
/// whole texture, as before.
const READ_HOLD: u64 = 4 << 20;

fn read_hold() -> u64 {
    static H: OnceLock<u64> = OnceLock::new();
    *H.get_or_init(|| if std::env::var("DS_NATIVE_TEX_YIELD").ok().as_deref() == Some("0") { u64::MAX } else { READ_HOLD })
}

/// A long read of guest memory: the lock for all of it, or its own range alone (`mem::RangeRead`).
enum Reads {
    All(parking_lot::RwLockReadGuard<'static, ()>),
    Range(crate::mem::RangeRead),
}

impl Reads {
    /// For the parts `parts` of the texture at `base`, no others.
    /// `why`: what `DS_PAGE_WHO` counts it as.
    fn new(why: usize, base: u64, plan: &Plan, parts: &[usize]) -> Reads {
        if crate::mem::reading_by_range() {
            let ends = parts.iter().map(|&i| plan.range(i));
            let (start, end) = ends.fold((u64::MAX, 0), |(s, e), (o, l)| (s.min(o), e.max(o + l)));
            crate::gpu::pagemap::touch(why, base + start.min(end), end - start.min(end));
            Reads::Range(crate::mem::RangeRead::new(base + start.min(end), base + end))
        } else {
            Reads::All(crate::mem::GUEST_READERS.read())
        }
    }

    /// Whoever waits to change the mapping goes first; whether anyone may have.
    fn pause(&mut self) -> bool {
        match self {
            Reads::All(l) => {
                parking_lot::RwLockReadGuard::bump(l);
                true
            }
            Reads::Range(r) => r.yielded(),
        }
    }
}

/// The guest-reader lock over a texture's parts, let go for a moment between pieces when a change of the
/// mapping waits for it; the parts mapped are looked at again then (`mapped`: a part once found
/// unmapped stays so).
struct Held<'a> {
    lock: Reads,
    table: &'a Table,
    base: u64,
    plan: &'a Plan,
    parts: &'a [usize],
    mapped: Vec<bool>,
    /// The mapping's generation `mapped` is known to hold at.
    seen: u64,
}

impl<'a> Held<'a> {
    fn new(table: &'a Table, base: u64, plan: &'a Plan, parts: &'a [usize]) -> Held<'a> {
        let lock = Reads::new(4, base, plan, parts);
        let mapped = mapped_now(table, base, plan, parts);
        Held { lock, table, base, plan, parts, mapped, seen: table.g0 }
    }

    /// Between two pieces: whoever waits to change the mapping goes first.
    fn pause(&mut self) {
        if read_hold() == u64::MAX {
            return;
        }
        if !self.lock.pause() {
            return;
        }
        // (From one piece to the next, not from the check's start: the title gives memory back in
        // dozens of small parts, the list of changes no longer reached back, and asking the system
        // about the whole texture after each part cost 2-3 ms with the next one waiting: 50-75 ms
        // of a frame, 2026-12-27.)
        if let Some(g) = crate::mem::untouched_since(self.seen, self.base, self.base + self.plan.size) {
            self.seen = g;
            return;
        }
        let now = mapped_now(self.table, self.base, self.plan, self.parts);
        for (m, n) in self.mapped.iter_mut().zip(now) {
            *m &= n;
        }
    }

    /// `hash_parts` over all of the parts, in pieces.
    fn hash(&mut self) -> Vec<u64> {
        let (plan, parts, hold) = (self.plan, self.parts, read_hold());
        let mut out = vec![UNMAPPED; parts.len()];
        let mut a = 0;
        while a < parts.len() {
            let (mut b, mut bytes) = (a, 0u64);
            while b < parts.len() && (b == a || bytes + plan.range(parts[b]).1 <= hold) {
                bytes += plan.range(parts[b]).1;
                b += 1;
            }
            if b == a + 1 && bytes > hold {
                if self.mapped[a] {
                    let (o, l) = plan.range(parts[a]);
                    let at = self.base + o;
                    let h = hash_between(at, l as usize, hold as usize, || {
                        self.pause();
                        self.mapped[a]
                    });
                    out[a] = h.unwrap_or(UNMAPPED);
                }
            } else {
                out[a..b].copy_from_slice(&hash_parts(self.base, plan, &parts[a..b], &self.mapped[a..b]));
            }
            a = b;
            if a < parts.len() {
                self.pause();
            }
        }
        out
    }
}

/// A piece of a first fill for the fill thread (`filler`): its parts (part, offset in `dst`,
/// mapped when the executor looked), the mapping table then, the staging ring's bytes it writes,
/// and the write held until they are written.
struct FillJob {
    base: u64,
    plan: Arc<Plan>,
    parts: Vec<(usize, usize, bool)>,
    table: Table,
    dst: usize,
    len: usize,
    /// When it was handed to the fill thread.
    at: std::time::Instant,
    _write: ::native::exec::host_writes::HostWrite,
}

/// Pieces handed to the fill thread, and those it is done with (counted by the batch: as many done as were sent once means
/// those sent by then are).
static FILLS_SENT: AtomicU64 = AtomicU64::new(0);
static FILLS_DONE: AtomicU64 = AtomicU64::new(0);

static FILL_TX: OnceLock<std::sync::mpsc::Sender<FillJob>> = OnceLock::new();

/// The guest-reader lock held by the fill thread for this many detiled bytes at most (a larger
/// part alone): a mapping change waits for it, and the memory manager's lock with it
/// (`mem::retry_deferred`), which the executor's looks at the mapping take.
const FILL_HOLD: u64 = 4 << 20;

/// The fill thread: each piece's mapped parts detiled into the ring's bytes, a batch of parts
/// at a time under the guest-reader lock and by its own look at the mapping (a part unmapped
/// since the executor's look zeroed instead, counted), the others zeroed; its write then done.
fn filler(rx: std::sync::mpsc::Receiver<FillJob>) {
    crate::gpu::pool::urgent();
    while let Ok(j) = rx.recv() {
        let mut jobs = vec![j];
        while fill_together() && jobs.len() < FILL_TOGETHER {
            let Ok(j) = rx.try_recv() else { break };
            jobs.push(j);
        }
        let n = jobs.len() as u64;
        if jobs.len() == 1 {
            fill_piece(jobs.pop().expect("one"));
            FILLS_DONE.fetch_add(n, Ordering::Release);
            continue;
        }
        // (Each piece whole on one thread of the pool, which may ask the others for its larger
        // mips; no thread waits for the lock with a piece's own parts handed out.)
        let jobs: Vec<parking_lot::Mutex<Option<FillJob>>> = jobs.into_iter().map(|j| parking_lot::Mutex::new(Some(j))).collect();
        crate::gpu::pool::for_each(jobs.len(), &|k| {
            let j = jobs[k].lock().take();
            if let Some(j) = j {
                fill_piece(j);
            }
        });
        FILLS_DONE.fetch_add(n, Ordering::Release);
    }
}

/// The pieces the fill thread takes at once at most, when that many wait: the title's streaming
/// hands over ~100 textures in one frame (~90 MiB), and one after another the last waited 20 ms
/// with the frame's submission (2026-12-27).
const FILL_TOGETHER: usize = 64;

/// `DS_NATIVE_FILL_TOGETHER=0`: the pieces one after another, as before.
fn fill_together() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var("DS_NATIVE_FILL_TOGETHER").ok().as_deref() != Some("0"))
}

/// One piece's bytes written (`filler`).
fn fill_piece(j: FillJob) {
    static SLOW: AtomicU64 = AtomicU64::new(0);
    let t0 = std::time::Instant::now();
    let (queued, mut locks, mut looks) = (j.at.elapsed(), std::time::Duration::ZERO, std::time::Duration::ZERO);
    let plan = &*j.plan;
    let idx: Vec<usize> = j.parts.iter().map(|p| p.0).collect();
    // SAFETY: `len` bytes of the staging ring the executor reserved for this piece: theirs
    // until the submission of its copy, which waits for this job's write.
    let dst = unsafe { std::slice::from_raw_parts_mut(j.dst as *mut u8, j.len) };
    let mut a = 0;
    while a < j.parts.len() {
        let (mut b, mut held) = (a, 0u64);
        while b < j.parts.len() && (b == a || held + plan.packed(j.parts[b].0) <= FILL_HOLD) {
            held += plan.packed(j.parts[b].0);
            b += 1;
        }
        let ps = &j.parts[a..b];
        let t1 = std::time::Instant::now();
        let _readers = Reads::new(2, j.base, plan, &idx[a..b]);
        let _at = ReaderAt::new(2);
        let t2 = std::time::Instant::now();
        let now = mapped_now_from(&j.table, j.base, plan, &idx[a..b], a);
        locks += t2 - t1;
        looks += t2.elapsed();
        let todo: Vec<(usize, usize)> = ps.iter().zip(&now).filter(|(p, m)| p.2 && **m).map(|(p, _)| (p.0, p.1)).collect();
        let end = todo.iter().map(|&(p, _)| plan.range(p)).map(|(o, l)| o + l).max().unwrap_or(0);
        // SAFETY: as in `first_fill`: only the parts mapped now, under the guest-reader lock.
        let src = unsafe { std::slice::from_raw_parts(j.base as *const u8, end as usize) };
        detile_parts(plan, src, &todo, dst);
        for (p, m) in ps.iter().zip(&now) {
            if !(p.2 && *m) {
                dst[p.1..p.1 + plan.packed(p.0) as usize].fill(0);
                if p.2 {
                    add(LATE_UNMAPPED, 1);
                }
            }
        }
        a = b;
    }
    add(FILLER_JOBS, 1);
    let took = t0.elapsed();
    add(FILLER_US, took.as_micros() as u64);
    // (What a slow piece was made of, for the frames that waited for it: the first 2,000.)
    if took + queued >= std::time::Duration::from_millis(8) && SLOW.fetch_add(1, Ordering::Relaxed) < 2000 {
        let ms = |d: std::time::Duration| d.as_secs_f64() * 1e3;
        crate::info!("native textures: a slow fill: {} KiB in {} parts took {:.1} ms (the lock {:.1}, the mapping {:.1}) after {:.1} ms in the queue", j.len >> 10, j.parts.len(), ms(took), ms(locks), ms(looks), ms(queued));
    }
}

/// A new texture's first fill: the write watch's marks over it taken first (what the title writes
/// from here on is the checks' to find), then in pieces of at most `PIECE` bytes each piece's
/// copy into `img` recorded after the work recorded so far, its bytes in the staging ring: the
/// mapped parts detiled straight into them and the others zeroed, by the fill thread (its
/// submission waits for that, `fill_async`) or here. The parts zeroed.
pub fn first_fill(ex: &mut Exec, img: &NImage, base: u64, plan: &Arc<Plan>, region: u32) -> Result<Vec<u32>, String> {
    fill(ex, img, base, plan, region, None)
}

/// `first_fill`; `again`: these parts alone, of a texture in use; those not mapped now are left as they are (work of a
/// frame before may still read them).
pub fn fill(ex: &mut Exec, img: &NImage, base: u64, plan: &Arc<Plan>, region: u32, again: Option<Vec<usize>>) -> Result<Vec<u32>, String> {
    let t0 = std::time::Instant::now();
    let mut pages = Vec::new();
    // (Again: the marks stay, for the checks.)
    if again.is_none() {
        let _ = super::watch::take(base, plan.size, &mut pages, Some(region), 4);
        let _ = super::watch::take_dirty(region);
    }
    add(FILL_TAKE_US, t0.elapsed().as_micros() as u64);
    if !pages.is_empty() {
        add(FILL_TAKE_HIT, 1);
        add(FILL_TAKE_PAGES, pages.len() as u64);
    }
    let n = plan.parts();
    let (mut i, mut bytes, mut zeroed) = (0usize, 0u64, Vec::new());
    // (`DS_NATIVE_WATCH_INIT`: a watched base's bytes as filled, for their summary: here.)
    let mut seen: Option<Vec<u8>> = super::images::watch_init(base).then(Vec::new);
    // (The parts the mapping names unmapped, mips the title has not streamed in, zeroed by the
    // GPU, not staged: two thirds of the first fills' bytes were such zeros, written by the fill
    // thread and copied over the bus, runs -222723 to -223527. One mapped since is copied in at
    // its next check, as one the fill found unmapped.)
    let keep = again.is_some();
    let mut all: Vec<usize> = again.unwrap_or_else(|| (0..n).collect());
    // (Parts whose bytes were given up for an image that held them, `once_on`: nothing to read. A new image of such memory
    // should not be: the old one is kept for as long.)
    if once_on() {
        ONCE_GOING.lock().retain(|g| g.0.base != base);
    }
    if (once_on() || freed_mode() != 0) && ::native::gpu::guest_blank(base, plan.size) {
        let lost: Vec<usize> = all.extract_if(.., |p| blank(base, plan, *p)).collect();
        if !lost.is_empty() && !keep {
            ex.zero_parts(img, &lost.iter().map(|&p| plan.level_layer(p)).collect::<Vec<_>>())?;
            zeroed.extend(lost.iter().map(|&p| p as u32));
        }
    }
    let staged: Vec<usize> = if seen.is_some() || !gpu_zeros() {
        all
    } else {
        let t = map_table(base, plan, &all);
        if t.whole {
            all
        } else {
            let (m, u): (Vec<(usize, usize)>, Vec<(usize, usize)>) = all.into_iter().enumerate().partition(|&(k, _)| t.parts[k]);
            let (m, u): (Vec<usize>, Vec<usize>) = (m.into_iter().map(|p| p.1).collect(), u.into_iter().map(|p| p.1).collect());
            if !u.is_empty() && !keep {
                let lp: Vec<(u32, u32)> = u.iter().map(|&p| plan.level_layer(p)).collect();
                ex.zero_parts(img, &lp)?;
                for &p in &u {
                    zeroed.push(p as u32);
                    add(FILL_ZEROED_BYTES, plan.packed(p));
                }
                // (A sparse texture's parts not bound read as zero: not written.)
                add(GPU_ZEROED_PARTS, Exec::with_memory(img, &lp).len() as u64);
            }
            m
        }
    };
    if cfg!(target_os = "macos") {
        // (Neighbouring parts as one range.)
        let mut r: Vec<(u64, u64)> = staged.iter().map(|&p| plan.range(p)).collect();
        r.sort_unstable();
        let mut k = 0;
        while k < r.len() {
            let (o, mut e) = (r[k].0, r[k].0 + r[k].1);
            while k + 1 < r.len() && r[k + 1].0 <= e {
                k += 1;
                e = e.max(r[k].0 + r[k].1);
            }
            k += 1;
            if e - o >= 256 << 10 {
                ::native::gpu::warm_guest(base + o, e - o);
            }
        }
    }
    let n = staged.len();
    let tx = (fill_async() && seen.is_none()).then(|| {
        FILL_TX.get_or_init(|| {
            let (tx, rx) = std::sync::mpsc::channel::<FillJob>();
            std::thread::Builder::new().name("native-fill".into()).spawn(move || filler(rx)).expect("the native fills' thread");
            tx
        })
    });
    while i < n {
        let mut j = i + 1;
        let mut len = (plan.packed(staged[i]) as usize).next_multiple_of(16);
        while j < n {
            let p = (plan.packed(staged[j]) as usize).next_multiple_of(16);
            if len + p > PIECE {
                break;
            }
            len += p;
            j += 1;
        }
        let idx: Vec<usize> = staged[i..j].to_vec();
        let (offs, len) = lay_out(plan, idx.iter().copied());
        // (The ring's bytes before the lock: taking them may wait for the GPU.)
        let (at, ptr) = ex.staging_block(len as u64)?;
        let table = map_table(base, plan, &idx);
        if let Some(tx) = tx {
            // (The write begun before the copy is recorded: no submission of it before its bytes.)
            let write = ::native::exec::host_writes::begin();
            let mapped = {
                let _readers = crate::mem::GUEST_READERS.read();
                mapped_now(&table, base, plan, &idx)
            };
            for (&(p, _), m) in offs.iter().zip(&mapped) {
                if !*m {
                    zeroed.push(p as u32);
                    add(FILL_ZEROED_BYTES, plan.packed(p) as u64);
                }
            }
            let parts: Vec<(usize, usize, bool)> = offs.iter().zip(&mapped).map(|(&(p, off), &m)| (p, off, m)).collect();
            let regions: Vec<vk::BufferImageCopy> = offs.iter().map(|&(p, off)| plan.region(p, at + off as u64)).collect();
            ex.upload_regions(img, &regions)?;
            let job = FillJob { base, plan: plan.clone(), parts, table, dst: ptr as usize, len, at: std::time::Instant::now(), _write: write };
            FILLS_SENT.fetch_add(1, Ordering::Release);
            tx.send(job).map_err(|_| "the fill thread is gone".to_string())?;
            bytes += len as u64;
            i = j;
            continue;
        }
        // SAFETY: `len` bytes of the staging ring, the executor's own until the copy recorded
        // below has run.
        let dst = unsafe { std::slice::from_raw_parts_mut(ptr, len) };
        {
            let _readers = crate::mem::GUEST_READERS.read();
            let _at = ReaderAt::new(1);
            let mapped = mapped_now(&table, base, plan, &idx);
            let todo: Vec<(usize, usize)> = offs.iter().zip(&mapped).filter(|(_, m)| **m).map(|(o, _)| *o).collect();
            let end = todo.iter().map(|&(p, _)| plan.range(p)).map(|(o, l)| o + l).max().unwrap_or(0);
            // SAFETY: guest memory is host memory at the same addresses; only the mapped parts'
            // ranges are read, under the guest-reader lock.
            let src = unsafe { std::slice::from_raw_parts(base as *const u8, end as usize) };
            detile_parts(plan, src, &todo, dst);
            for (&(p, off), m) in offs.iter().zip(&mapped) {
                if !*m {
                    dst[off..off + plan.packed(p) as usize].fill(0);
                    zeroed.push(p as u32);
                    add(FILL_ZEROED_BYTES, plan.packed(p) as u64);
                }
            }
            if let Some(v) = seen.as_mut() {
                for &(p, off) in &offs {
                    v.extend_from_slice(&dst[off..off + plan.packed(p) as usize]);
                }
            }
        }
        let regions: Vec<vk::BufferImageCopy> = offs.iter().map(|&(p, off)| plan.region(p, at + off as u64)).collect();
        ex.upload_regions(img, &regions)?;
        bytes += len as u64;
        i = j;
    }
    if let Some(v) = seen {
        crate::info!("native exec: watch init: {base:#x} {:?}: its first fill from guest memory ({} parts, {} of them not mapped, zeroed): {}", img.desc.format, n, zeroed.len(), super::images::watch_stats(img.desc.format, &v));
    }
    add(FILLS, 1);
    add(FILL_BYTES, bytes);
    add(FILL_US, t0.elapsed().as_micros() as u64);
    add(FILL_ZEROED, zeroed.len() as u64);
    Ok(zeroed)
}

/// A texture for the checking thread: its image's key and generation, its memory and layout, its
/// write tracker's region, the parts its first fill zeroed.
pub struct Job {
    pub key: ImageKey,
    pub generation: u64,
    pub base: u64,
    pub plan: Arc<Plan>,
    pub region: u32,
    pub zeroed: Arc<Vec<u32>>,
}

/// The parts of a texture the checking thread found changed, detiled at their offsets in
/// `bytes` (laid out by `lay_out`), for the executor's next flip.
pub struct Ready {
    pub key: ImageKey,
    pub generation: u64,
    parts: Vec<(usize, usize)>,
    bytes: Vec<u8>,
}

impl Ready {
    pub fn part_ids(&self) -> Vec<usize> {
        self.parts.iter().map(|p| p.0).collect()
    }

    /// The parts it copies in.
    pub fn parts_len(&self) -> usize {
        self.parts.len()
    }
}

struct Batch {
    jobs: Vec<Job>,
    forget: Vec<(ImageKey, u64)>,
}

static TX: OnceLock<std::sync::mpsc::SyncSender<Batch>> = OnceLock::new();
static READY: parking_lot::Mutex<Vec<Ready>> = parking_lot::Mutex::new(Vec::new());
/// Detiled bytes waiting in `READY`: past `HELD_MAX` the checking thread leaves the rest of its
/// batch (their marks not taken: a later turn finds them).
static HELD: AtomicU64 = AtomicU64::new(0);
const HELD_MAX: u64 = 256 << 20;

/// Hands the checking thread a batch: the textures to check and those given up since the last
/// (`(key, generation)`, their state dropped). Err (with `forget` back) while it is still on the
/// last one: the caller tries at its next flip.
pub fn send(jobs: Vec<Job>, forget: Vec<(ImageKey, u64)>) -> Result<(), Vec<(ImageKey, u64)>> {
    let tx = TX.get_or_init(|| {
        let (tx, rx) = std::sync::mpsc::sync_channel::<Batch>(1);
        std::thread::Builder::new().name("native-tex".into()).spawn(move || worker(rx)).expect("the native textures' thread");
        tx
    });
    match tx.try_send(Batch { jobs, forget }) {
        Ok(()) => Ok(()),
        Err(std::sync::mpsc::TrySendError::Full(b) | std::sync::mpsc::TrySendError::Disconnected(b)) => {
            add(BUSY, 1);
            Err(b.forget)
        }
    }
}

/// The checking thread's changed parts so far.
pub fn take_ready() -> Vec<Ready> {
    let v = std::mem::take(&mut *READY.lock());
    HELD.fetch_sub(v.iter().map(|r| r.bytes.len() as u64).sum(), Ordering::Relaxed);
    v
}

/// The checking thread's state of a texture: its generation, its parts' hashes as last copied in
/// (or `NONE`, `UNMAPPED`, `ZEROED`), its checks so far, its memory and layout (the audit).
struct Seen {
    generation: u64,
    hashes: Vec<u64>,
    /// Each part's points (`sample`) just before it was last hashed; the whole reads in a row that
    /// found nothing, and the check the next one is due at.
    samples: Vec<u64>,
    calm: u32,
    next_whole: u64,
    checks: u64,
    base: u64,
    plan: Arc<Plan>,
    region: u32,
    /// Its guest blocks an image of it makes needless (`once_step`), and whether something told of a change at this check.
    quiet: Option<Quiet>,
    told: bool,
    /// The checking thread's batch that last checked it (`BATCHES`): the audit tells the
    /// textures in use (checked in the last few batches) from the idle ones.
    last: u64,
}

/// The checking thread's batches so far.
static BATCHES: AtomicU64 = AtomicU64::new(0);

/// `DS_NATIVE_TEX_AUDIT=1` (diagnosis, the green floor after a reload; the user, 2026-12-11):
/// each texture's parts hashed once after its first check, so that `native texaudit` can tell
/// every part whose bytes in guest memory differ from what was copied in.
fn audit_on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var("DS_NATIVE_TEX_AUDIT").ok().as_deref() == Some("1"))
}

/// (`DS_NATIVE_TEX_ONCE=0`: not.) A streamed texture's bytes once in memory, not twice. Its image holds them, and nothing else reads
/// the title's copy, 1.55-1.9 GiB at a time (2027-01-01): once a texture is filled and nothing told of a change for
/// `ONCE_AFTER`, its whole blocks of guest memory are lent to other blocks (`vkm_alias_drop`), and its image is kept for as long
/// as the title keeps that memory. A mip the title streams in later is committed anew, told and read as before.
/// `trap` (diagnosis): the addresses closed too, so that whoever reads them ends the game and shows itself.
fn once_mode() -> u8 {
    static ON: OnceLock<u8> = OnceLock::new();
    *ON.get_or_init(|| match std::env::var("DS_NATIVE_TEX_ONCE").ok().as_deref() {
        _ if !streamed_on() || !cfg!(target_os = "macos") => 0,
        Some("0") => 0,
        Some("trap") => 2,
        _ => 1,
    })
}
pub fn once_on() -> bool {
    once_mode() != 0
}
const ONCE_AFTER: std::time::Duration = std::time::Duration::from_secs(3);
/// (`DS_NATIVE_TEX_ONCE_MS`: another time, a test's.)
fn once_after() -> std::time::Duration {
    static D: OnceLock<std::time::Duration> = OnceLock::new();
    *D.get_or_init(|| std::env::var("DS_NATIVE_TEX_ONCE_MS").ok().and_then(|v| v.parse().ok()).map_or(ONCE_AFTER, std::time::Duration::from_millis))
}

/// For `once_line`.
pub fn raw_line() -> String {
    let v: Vec<u64> = RAW.iter().map(|a| a.load(Ordering::Relaxed)).collect();
    format!("{} textures over memory given up filled with its bytes out of the images that had them ({} blocks, {} nobody had), {} blocks ({} MiB) kept because of bytes outside their textures' texels", v[0], v[1], v[2], v[3], v[3] >> 4)
}

/// Textures and blocks given up so far, new images of them, those of these that no image had the bytes for, the images
/// that could not go because they alone hold them, the title's copies into given-up memory, blocks left that are another allocator's.
static ONCE: [AtomicU64; 7] = [const { AtomicU64::new(0) }; 7];

/// `DS_NATIVE_TEX_RAW=0`: a texture over bytes given up takes only what another image of its own size and format has (diagnosis;
/// then up to one in a hundred loads left one without bytes, 2027-01-01).
pub fn raw_on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var("DS_NATIVE_TEX_RAW").ok().as_deref() != Some("0"))
}
/// Textures that got guest memory's bytes back through the image that had them (`raw_back`), blocks of it, blocks nobody had,
/// blocks not given up because an image would not give them back to the byte.
static RAW: [AtomicU64; 4] = [const { AtomicU64::new(0) }; 4];

/// The texture whose image had each block's bytes when it was given up, by block.
static GIVER: parking_lot::Mutex<Option<std::collections::HashMap<u64, (ImageKey, Arc<Plan>)>>> = parking_lot::Mutex::new(None);

/// The textures that gave up what `parts` of the texture at `base` need, each with its blocks; and how many blocks nobody had.
pub fn givers(base: u64, plan: &Plan, parts: &[usize]) -> (Vec<(ImageKey, Arc<Plan>, Vec<u64>)>, usize) {
    let g = GIVER.lock();
    let none = std::collections::HashMap::new();
    let m = g.as_ref().unwrap_or(&none);
    let mut blocks: Vec<u64> = parts.iter().map(|&i| plan.range(i)).flat_map(|(o, l)| (base + o) >> 16..(base + o + l).div_ceil(1 << 16)).collect();
    blocks.sort_unstable();
    blocks.dedup();
    let (mut v, mut nobody): (Vec<(ImageKey, Arc<Plan>, Vec<u64>)>, usize) = (Vec::new(), 0);
    for b in blocks.into_iter().filter(|b| ::native::gpu::guest_given(b << 16, 1 << 16)) {
        let Some((k, p)) = m.get(&b) else {
            RAW[2].fetch_add(1, Ordering::Relaxed);
            nobody += 1;
            continue;
        };
        match v.iter_mut().find(|x| x.0 == *k) {
            Some(x) => x.2.push(b),
            None => v.push((*k, p.clone(), vec![b])),
        }
    }
    (v, nobody)
}

/// `parts` of the texture at `base` as guest memory would give them: its own bytes where it has them, and where they were given
/// up the bytes of the images they were given up to (`from`: each texture, its plan, its blocks, its image's content and where
/// each level lies in it). Whatever the formats: an image holds the title's blocks as they were.
pub fn raw_back(key: &ImageKey, plan: &Plan, parts: &[usize], from: &[(ImageKey, Arc<Plan>, Vec<u64>, Vec<u8>, Vec<(u32, u64)>)]) -> Ready {
    const P: u64 = 16 << 10;
    let base = key.base;
    let mut raw = vec![0u8; plan.size as usize];
    {
        // (The system is asked, not our table: a reader that takes `MEM` waits for ever for the one who holds it and waits
        // for the readers, as an unmap does. The load of 4-3 stood still so, 2027-01-02.)
        let _readers = crate::mem::GUEST_READERS.read();
        for &i in parts {
            let (o, l) = plan.range(i);
            if crate::gpu::cp::valid(base + o, l) && crate::mem::os_readable(base + o, l) {
                // SAFETY: mapped now, under the guest-reader lock (as `guest_parts`).
                unsafe { std::ptr::copy_nonoverlapping((base + o) as *const u8, raw.as_mut_ptr().add(o as usize), l as usize) };
            }
        }
    }
    for (k, p, blocks, bytes, levels) in from {
        let lo = blocks.first().map_or(0, |b| b << 16);
        let hi = blocks.last().map_or(0, |b| (b + 1) << 16);
        // (Host pages: only those whose bytes were given up, the title may have written the others since.)
        let want: Vec<bool> = (lo / P..hi / P).map(|q| blocks.binary_search(&(q * P >> 16)).is_ok() && ::native::gpu::guest_given(q * P, P)).collect();
        let e = p.elem as usize;
        for i in 0..p.parts() {
            let (o, l) = p.range(i);
            if k.base + o >= hi || k.base + o + l <= lo {
                continue;
            }
            let (level, layer) = p.level_layer(i);
            let Some(&(_, at)) = levels.iter().find(|x| x.0 == level) else { continue };
            let at = at as usize + layer as usize * p.packed(i) as usize;
            p.each(i, |off, n| {
                let g = k.base + off;
                if g < lo || g >= hi || g < base || !want[((g - lo) / P) as usize] {
                    return;
                }
                let d = (g - base) as usize;
                if let (Some(d), Some(s)) = (raw.get_mut(d..d + e), bytes.get(at + n..at + n + e)) {
                    d.copy_from_slice(s);
                }
            });
        }
        RAW[1].fetch_add(blocks.len() as u64, Ordering::Relaxed);
    }
    RAW[0].fetch_add(1, Ordering::Relaxed);
    let (parts, len) = lay_out(plan, parts.iter().copied());
    let mut bytes = vec![0u8; len];
    for &(i, off) in &parts {
        plan.detile(&raw, i, &mut bytes[off..off + plan.packed(i) as usize]);
    }
    Ready { key: *key, generation: 0, parts, bytes }
}

/// Whether bytes of part `i` of the texture at `base` were given up.
fn blank(base: u64, plan: &Plan, i: usize) -> bool {
    let (o, l) = plan.range(i);
    ::native::gpu::guest_blank(base + o, l)
}
pub fn given(base: u64, plan: &Plan, i: usize) -> bool {
    let (o, l) = plan.range(i);
    ::native::gpu::guest_given(base + o, l)
}

/// The levels of a new image with parts whose bytes were given up: another image of that memory has them.
pub fn levels_given(base: u64, plan: &Plan) -> Vec<u32> {
    if !once_on() || !::native::gpu::guest_given(base, plan.size) {
        return Vec::new();
    }
    let mut v: Vec<u32> = (0..plan.parts()).filter(|&i| given(base, plan, i)).map(|i| plan.level_layer(i).0).collect();
    v.dedup();
    v
}
/// Such an image, whether its levels were copied from that other one.
pub fn note_given(k: &ImageKey, size: u64, levels: &[u32], from: Option<&ImageKey>, there: &str) {
    if ONCE[2].fetch_add(1, Ordering::Relaxed) < 60 || from.is_none() {
        let what = from.map_or("LEFT ZEROED, no image of theirs is there".to_string(), |f| format!("copied from its image {:?} {}x{}x{} ({} levels)", f.format, f.width, f.height, f.layers, f.levels));
        crate::info!("native textures: {:#x} {:?} {}x{}x{} ({} levels) made anew over bytes given up, its levels {levels:?} {what}; {} {there}", k.base, k.format, k.width, k.height, k.layers, k.levels, gave_by(k.base, size));
    }
    if from.is_none() {
        ONCE[3].fetch_add(1, Ordering::Relaxed);
    }
}

/// Whether the image of `plan`'s memory at `base` alone holds some of its bytes, or soon will (`once_take`).
pub fn once_held(key: &ImageKey, plan: &Plan) -> bool {
    // (Those on their way first: given up meanwhile, they are found there.)
    once_on() && (ONCE_GOING.lock().iter().any(|g| g.0 == *key) || ::native::gpu::guest_given(key.base, plan.size)) && {
        ONCE[4].fetch_add(1, Ordering::Relaxed);
        true
    }
}

/// Whether bytes of [base, base + size) are only where `key`'s image was put (`images::Reg::cold`), or soon will be.
pub fn once_gone(key: &ImageKey, size: u64) -> bool {
    ONCE_GOING.lock().iter().any(|g| g.0 == *key) || ::native::gpu::guest_given(key.base, size)
}

/// Whether `key`'s blocks are agreed to be given up and not given up yet.
pub fn once_going(key: &ImageKey) -> bool {
    ONCE_GOING.lock().iter().any(|g| g.0 == *key)
}

/// Who gave up each block last (diagnosis, `once_line`'s switch): its texture, when.
static GAVE_BY: parking_lot::Mutex<Option<std::collections::HashMap<u64, (ImageKey, std::time::Instant)>>> = parking_lot::Mutex::new(None);
pub fn gave_by(base: u64, size: u64) -> String {
    let g = GAVE_BY.lock();
    let Some(m) = g.as_ref() else { return String::new() };
    let mut v: Vec<(u64, u32, u32, u32, u64)> = (base >> 16..(base + size).div_ceil(1 << 16)).filter(|b| ::native::gpu::guest_given(b << 16, 1 << 16)).filter_map(|b| m.get(&b)).map(|(k, t)| (k.base, k.width, k.height, k.levels, t.elapsed().as_secs())).collect();
    v.dedup();
    v.truncate(6);
    format!("given up by (base, size, levels, s ago) {v:x?}")
}

/// The title's page allocator handed out [at, at + n), mapped before (the lifted library's `ds_taken`): a library that tells of it
/// is what giving up needs, `once_step`.
pub fn taken(at: u64, n: u64) {
    TAKEN[0].fetch_add(1, Ordering::Relaxed);
    if once_on() || freed_mode() != 0 {
        let t0 = std::time::Instant::now();
        TAKEN[1].fetch_add(::native::gpu::guest_taken(at, n) as u64, Ordering::Relaxed);
        TAKEN[2].fetch_add(t0.elapsed().as_nanos() as u64, Ordering::Relaxed);
    }
}
/// (`DS_NATIVE_FREED=0`: not.) The memory of pages the title has freed goes back to macOS until it hands them out again, and what was
/// kept of a texture's bytes there is dropped. `trap` (diagnosis): their addresses closed meanwhile.
fn freed_mode() -> u8 {
    static ON: OnceLock<u8> = OnceLock::new();
    *ON.get_or_init(|| match std::env::var("DS_NATIVE_FREED").ok().as_deref() {
        _ if !cfg!(target_os = "macos") => 0,
        Some("0") => 0,
        Some("trap") => 2,
        _ => 1,
    })
}
/// The title's page allocator is about to put [at, at + n) on its list of free pages, mapped as they are (the lifted library's
/// `ds_freed`).
pub fn freed(at: u64, n: u64) {
    if freed_mode() != 0 && TAKEN[0].load(Ordering::Relaxed) != 0 {
        ::native::gpu::guest_freed(at, n, super::exec::flips_done());
    }
}
/// Such times, the blocks given up that got memory again then, and the time it took (ns).
static TAKEN: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];

/// A texture nothing told of a change of since `at`: the fill pieces sent by then, its blocks (guest address, `guest_seq`) that
/// lie whole in parts its image holds, and whether they were handed on. `flip`: the executor's then (`ONCE_NOW`).
struct Quiet {
    at: std::time::Instant,
    flip: u64,
    fills: u64,
    blocks: Vec<(u64, u32)>,
    asked: bool,
}

/// `VKM_ALIAS_WATCH=1` (diagnosis): once a second, whether anyone wrote into memory given up without our hearing of it.
fn silent_look() {
    static ON: OnceLock<bool> = OnceLock::new();
    static LAST: parking_lot::Mutex<Option<(std::time::Instant, u32)>> = parking_lot::Mutex::new(None);
    if !*ON.get_or_init(|| std::env::var("VKM_ALIAS_WATCH").ok().as_deref() == Some("1")) {
        return;
    }
    let mut l = LAST.lock();
    if l.is_some_and(|l| l.0.elapsed() < std::time::Duration::from_secs(1)) {
        return;
    }
    let n = ::native::gpu::guest_silent();
    if l.is_none_or(|l| l.1 != n) {
        crate::info!("native textures: {n} blocks given up hold bytes nobody told of");
    }
    *l = Some((std::time::Instant::now(), n));
}

/// Textures whose blocks may be given up, for the executor to agree to (`once_take`).
static ONCE_READY: parking_lot::Mutex<Vec<(ImageKey, u64, u64, Arc<Plan>, Vec<(u64, u32)>)>> = parking_lot::Mutex::new(Vec::new());
/// Those it did not agree to: asked about again once they have been quiet for as long again.
static ONCE_AGAIN: parking_lot::Mutex<Vec<ImageKey>> = parking_lot::Mutex::new(Vec::new());
/// The executor's flip as the images count it (`Reg::now`).
static ONCE_NOW: AtomicU64 = AtomicU64::new(0);
/// Those agreed to, on their way.
static ONCE_GOING: parking_lot::Mutex<Vec<(ImageKey, Arc<Plan>, Vec<(u64, u32)>)>> = parking_lot::Mutex::new(Vec::new());

/// Ranges (offset, length) that touch or meet as one.
fn joined(mut r: Vec<(u64, u64)>) -> Vec<(u64, u64)> {
    r.sort_unstable();
    let mut v: Vec<(u64, u64)> = Vec::with_capacity(r.len());
    for (o, l) in r {
        match v.last_mut() {
            Some(p) if o <= p.0 + p.1 => p.1 = p.1.max(o + l - p.0),
            _ => v.push((o, l)),
        }
    }
    v
}

/// (`DS_NATIVE_TEX_ONCE_STATIC=0`: not; `trap`: their addresses closed, diagnosis.) The title's big textures loaded once at the start too,
/// not only the streamed ones: 4096x4096x5 RGBA8 in every level (320 MiB), a level's 8192x8192 BC6H light map (85 MiB). In a tour
/// of all levels with their addresses closed nobody read or wrote them (2027-01-01).
fn static_mode() -> u8 {
    static ON: OnceLock<u8> = OnceLock::new();
    *ON.get_or_init(|| match std::env::var("DS_NATIVE_TEX_ONCE_STATIC").ok().as_deref() {
        Some("0") => 0,
        Some("trap") => 2,
        _ => 1,
    })
}
fn static_big(j: &Job) -> bool {
    // (Colours only: 1024x1024x80 R32F is the local lights' shadow maps, which the GPU draws into; and what an image gives back.)
    let colours = matches!(j.key.format, vk::Format::R8G8B8A8_UNORM | vk::Format::R8G8B8A8_SRGB) || j.plan.block;
    // (Not 2048x4096x2 RGBA8, 64 MiB, of the character's creation: it may be written again as the player changes the face, and
    // a write into memory given up that is not the streaming's would be lost.)
    static_mode() != 0 && j.plan.size >= 80 << 20 && colours && !j.key.ty3d && !streamed_id(j.base)
}

/// After a texture's check (`changed`: parts of it go to the image).
fn once_step(j: &Job, s: &mut Seen, changed: bool) {
    if changed || s.told || TAKEN[0].load(Ordering::Relaxed) == 0 || !(streamed_id(j.base) || static_big(j)) || crate::gpu::images::is_depth(j.key.format) {
        s.quiet = None;
        return;
    }
    let plan = &*j.plan;
    match &mut s.quiet {
        None => {
            const B: u64 = 64 << 10;
            let held: Vec<(u64, u64)> = (0..plan.parts())
                .filter(|&i| s.hashes[i] != ZEROED && s.hashes[i] != UNMAPPED)
                .map(|i| plan.range(i))
                .filter(|&(o, l)| crate::gpu::cp::valid(j.base + o, l) && crate::mem::host_readable(j.base + o, l))
                .collect();
            let held = joined(held);
            let mut blocks: Vec<(u64, u32)> = held.iter().flat_map(|&(o, l)| (j.base + o).div_ceil(B)..(j.base + o + l) / B).map(|b| (b * B, ::native::gpu::guest_seq(b * B))).filter(|b| b.1 != 0).collect();
            // (Each block the streaming allocator's: a texture's layout may reach past what the title gave it, into memory of
            // others, committed since the start.)
            let n = blocks.len();
            let own = crate::engine::owner(j.base);
            blocks.retain(|b| crate::engine::owner(b.0) == own);
            if blocks.len() < n && ONCE[6].fetch_add((n - blocks.len()) as u64, Ordering::Relaxed) < 400 {
                crate::info!("native textures: {:#x} {}x{}x{} {:?} ({} levels): {} of {n} blocks are another allocator's ({:#x} {})", j.base, j.key.width, j.key.height, j.key.layers, j.key.format, j.key.levels, n - blocks.len(), held.first().map_or(0, |h| j.base + h.0), held.first().map_or(0, |h| crate::engine::owner(j.base + h.0)));
            }
            blocks.sort_unstable();
            blocks.dedup();
            s.quiet = Some(Quiet { at: std::time::Instant::now(), flip: ONCE_NOW.load(Ordering::Relaxed), fills: FILLS_SENT.load(Ordering::Acquire), asked: blocks.is_empty(), blocks });
        }
        Some(q) if !q.asked && q.at.elapsed() >= once_after() && FILLS_DONE.load(Ordering::Acquire) >= q.fills => {
            q.asked = true;
            let mut blocks = std::mem::take(&mut q.blocks);
            if raw_on() {
                let _readers = crate::mem::GUEST_READERS.read();
                if crate::gpu::cp::valid(j.base, plan.size) {
                    plan.whole_in_image(j.base, &mut blocks);
                }
            }
            if !blocks.is_empty() {
                ONCE_READY.lock().push((j.key, j.generation, q.flip, j.plan.clone(), blocks));
            }
        }
        _ => {}
    }
}

/// On the executor's thread, at a flip, after the changed parts are copied in: of the textures ready to lose their guest copy,
/// those `holds` (key, generation, the flip since which nothing of it changed) says have their image still go on to `once_drop`.
pub fn once_take(now: u64, holds: impl Fn(&ImageKey, u64, u64) -> bool) {
    if !once_on() {
        return;
    }
    ONCE_NOW.store(now, Ordering::Relaxed);
    let v = std::mem::take(&mut *ONCE_READY.lock());
    for (k, g, since, p, b) in v {
        if holds(&k, g, since) {
            ONCE_GOING.lock().push((k, p, b));
        } else {
            ONCE_AGAIN.lock().push(k);
        }
    }
}

/// The blocks agreed to, given up: on the checking thread, between two batches, so that no check reads them meanwhile. (A fill
/// of the same memory takes its texture off the list first, or finds the blocks gone.)
fn once_drop() {
    loop {
        let mut g = ONCE_GOING.lock();
        let Some((k, p, b)) = g.first() else { return };
        // (Before the blocks go: who asks for one given up finds who had it.)
        GIVER.lock().get_or_insert_default().extend(b.iter().map(|x| (x.0 >> 16, (*k, p.clone()))));
        let n = ::native::gpu::guest_drop(b, once_mode() == 2 || static_mode() == 2 && !streamed_id(k.base));
        if !streamed_id(k.base) {
            crate::info!("native textures: {:#x} {}x{}x{} {:?}, allocator {}: {n} of {} blocks given up", k.base, k.width, k.height, k.layers, k.format, crate::engine::owner(k.base), b.len());
        }
        if super::exec::image_census_on() {
            let now = std::time::Instant::now();
            GAVE_BY.lock().get_or_insert_default().extend(b.iter().map(|x| (x.0 >> 16, (*k, now))));
        }
        g.swap_remove(0);
        drop(g);
        ONCE[0].fetch_add(1, Ordering::Relaxed);
        ONCE[1].fetch_add(n as u64, Ordering::Relaxed);
    }
}

/// An audit asked (`native texaudit`): 1 to log, 2 to log and copy the stale parts in.
static AUDIT: AtomicU64 = AtomicU64::new(0);

/// `native texaudit [fix]` (control): at the checking thread's next batch, every texture it
/// knows hashed whole against what was copied in (`audit`).
pub fn request_audit(fix: bool) {
    AUDIT.store(if fix { 2 } else { 1 }, Ordering::Relaxed);
    if !audit_on() {
        crate::info!("native textures: an audit asked without DS_NATIVE_TEX_AUDIT=1: only the parts hashed before are compared");
    }
}

/// The parts of `s` not hashed yet hashed now where mapped (the audit's baseline), after its
/// check: a write found by the check was copied in first.
fn hash_ahead(s: &mut Seen) {
    let n = s.plan.parts();
    let todo: Vec<usize> = (0..n).filter(|&i| s.hashes[i] == NONE).collect();
    if todo.is_empty() {
        return;
    }
    let table = map_table(s.base, &s.plan, &todo);
    let hs = Held::new(&table, s.base, &s.plan, &todo).hash();
    for (k, &i) in todo.iter().enumerate() {
        if hs[k] != UNMAPPED {
            s.hashes[i] = hs[k];
        }
    }
}

/// Every known texture checked as at a flip (its marks taken, what they show copied in), then
/// hashed whole against its hashes as copied in: a part that differs then changed with no mark
/// to show it (a missed update). Logged: the first 40 such textures, whether each is in use
/// (checked in the last 8 batches) and whether the write watch knows its memory, and the totals.
/// With `fix` the stale parts are copied in at the executor's next flip.
fn audit(seen: &mut crate::gpu::fx::Map<ImageKey, Seen>, fix: bool, pages: &mut Vec<u64>) {
    let t0 = std::time::Instant::now();
    let now = BATCHES.load(Ordering::Relaxed);
    let (mut textures, mut parts_n, mut compared, mut not_known, mut logged) = (0u64, 0u64, 0u64, 0u64, 0u64);
    // (Stale textures, parts and MiB: [in use, idle] x [memory known, not known].)
    let mut st = [[(0u64, 0u64, 0u64); 2]; 2];
    let mut pending = 0u64;
    for (k, s) in seen.iter_mut() {
        textures += 1;
        let n = s.plan.parts();
        parts_n += n as u64;
        let j = Job { key: *k, generation: s.generation, base: s.base, plan: s.plan.clone(), region: s.region, zeroed: Arc::new(Vec::new()) };
        if let Some(r) = check(&j, s, pages) {
            pending += r.parts.len() as u64;
            HELD.fetch_add(r.bytes.len() as u64, Ordering::Relaxed);
            READY.lock().push(r);
        }
        pages.clear();
        let known = super::watch::take(s.base, s.plan.size, pages, Some(s.region), 4).is_some();
        if !pages.is_empty() {
            // (Written between the check and this take: left to the next check.)
            super::watch::mark_region(s.region, pages);
        }
        let all: Vec<usize> = (0..n).collect();
        let table = map_table(s.base, &s.plan, &all);
        let readers = crate::mem::GUEST_READERS.read();
        let mapped = mapped_now(&table, s.base, &s.plan, &all);
        let hs = hash_parts(s.base, &s.plan, &all, &mapped);
        let mut up = Vec::new();
        let mut bytes_up = 0u64;
        for i in 0..n {
            let (h, before) = (hs[i], s.hashes[i]);
            if h == UNMAPPED {
                continue;
            }
            if before == NONE || before == UNMAPPED || before == ZEROED {
                not_known += 1;
                continue;
            }
            compared += 1;
            if h != before {
                bytes_up += s.plan.range(i).1;
                up.push(i);
            }
        }
        if up.is_empty() {
            drop(readers);
            continue;
        }
        let in_use = now.saturating_sub(s.last) <= 8;
        let e = &mut st[!in_use as usize][!known as usize];
        e.0 += 1;
        e.1 += up.len() as u64;
        e.2 += bytes_up;
        if logged < 40 && in_use {
            logged += 1;
            crate::info!("native textures: audit: {:#x} {}x{}x{} {:?} ({} levels), in use, its memory {}: {} of its {} parts changed with no mark (the first {:?}; checks {})", k.base, k.width, k.height, k.layers, k.format, k.levels, if known { "watched" } else { "not watched" }, up.len(), n, &up[..up.len().min(6)], s.checks);
        }
        if fix {
            let (parts, len) = lay_out(&s.plan, up.iter().copied());
            let mut bytes = vec![0u8; len];
            let end = up.iter().map(|&i| s.plan.range(i)).map(|(o, l)| o + l).max().unwrap_or(0);
            // SAFETY: as in `first_fill`.
            let src = unsafe { std::slice::from_raw_parts(s.base as *const u8, end as usize) };
            detile_parts(&s.plan, src, &parts, &mut bytes);
            for &i in &up {
                s.hashes[i] = hs[i];
            }
            HELD.fetch_add(bytes.len() as u64, Ordering::Relaxed);
            READY.lock().push(Ready { key: *k, generation: s.generation, parts, bytes });
        }
        drop(readers);
    }
    let f = |e: (u64, u64, u64)| format!("{} textures, {} parts, {:.1} MiB", e.0, e.1, e.2 as f64 / 1048576.0);
    crate::info!("native textures: audit{}: {textures} textures ({parts_n} parts): {compared} parts compared, {not_known} never hashed; {pending} parts written since their last check copied in first; changed with no mark: in use, memory watched: {}; in use, not watched: {}; idle, watched: {}; idle, not watched: {}; {:.0} ms", if fix { " (the stale parts copied in)" } else { "" }, f(st[0][0]), f(st[0][1]), f(st[1][0]), f(st[1][1]), t0.elapsed().as_secs_f64() * 1000.0);
}


fn worker(rx: std::sync::mpsc::Receiver<Batch>) {
    let mut seen: crate::gpu::fx::Map<ImageKey, Seen> = Default::default();
    let mut pages = Vec::new();
    while let Ok(b) = rx.recv() {
        let t0 = std::time::Instant::now();
        for (k, g) in b.forget {
            if seen.get(&k).is_some_and(|s| s.generation == g) {
                seen.remove(&k);
            }
        }
        for j in b.jobs {
            if HELD.load(Ordering::Relaxed) >= HELD_MAX {
                break;
            }
            let n = j.plan.parts();
            let fresh = || {
                let mut hashes = vec![NONE; n];
                for &z in j.zeroed.iter() {
                    if let Some(h) = hashes.get_mut(z as usize) {
                        *h = ZEROED;
                    }
                }
                Seen { generation: j.generation, samples: vec![0; hashes.len()], calm: 0, next_whole: 1, hashes, checks: 0, base: j.base, plan: j.plan.clone(), region: j.region, quiet: None, told: false, last: 0 }
            };
            let s = seen.entry(j.key).or_insert_with(fresh);
            if s.generation != j.generation || s.hashes.len() != n {
                *s = fresh();
            }
            s.last = BATCHES.load(Ordering::Relaxed);
            let r = check(&j, s, &mut pages);
            if once_on() {
                once_step(&j, s, r.is_some());
            }
            if let Some(r) = r {
                HELD.fetch_add(r.bytes.len() as u64, Ordering::Relaxed);
                READY.lock().push(r);
            }
            if audit_on() && s.checks == 1 {
                hash_ahead(s);
            }
        }
        if once_on() {
            once_drop();
            for k in ONCE_AGAIN.lock().drain(..) {
                if let Some(s) = seen.get_mut(&k) {
                    s.quiet = None;
                }
            }
        }
        if freed_mode() != 0 {
            ::native::gpu::guest_rest(freed_mode() == 2, super::exec::flips_done());
            silent_look();
        }
        let a = AUDIT.swap(0, Ordering::Relaxed);
        if a != 0 {
            audit(&mut seen, a == 2, &mut pages);
        }
        BATCHES.fetch_add(1, Ordering::Relaxed);
        add(WORK_US, t0.elapsed().as_micros() as u64);
        calm_report();
    }
}

/// One texture's check: what was written since the last (what others told its region: file
/// reads, mapping changes, the executor's write-backs, others' takes of the write watch; then the
/// write watch's own marks over it, taken now, later writes left to the next check), the parts
/// written hashed, and those whose bytes changed detiled. A part rewritten with the same bytes is
/// left (the title does that often: main counted 16,143 of 16,146 such re-uploads unchanged); a
/// part never hashed is copied in at its first write (its hash kept from then), not hashed ahead.
fn check(j: &Job, s: &mut Seen, pages: &mut Vec<u64>) -> Option<Ready> {
    add(CHECKS, 1);
    s.checks += 1;
    let plan = &*j.plan;
    let (base, size) = (j.base, plan.size);
    let mut ranges: Vec<(u64, u64)> = Vec::new();
    let mut whole = false;
    if let Some(parts) = super::watch::take_dirty(j.region) {
        match parts {
            Some(p) => ranges.extend(p),
            None => whole = true,
        }
    }
    pages.clear();
    let known = super::watch::take(base, size, pages, Some(j.region), 4).is_some();
    ranges.extend(pages.iter().map(|&p| (p, 4096u64)));
    s.told = whole || !ranges.is_empty();
    // (Where the write watch cannot tell: every part hashed at every eighth check.)
    if !known {
        add(UNKNOWN, 1);
    }
    let block = super::images::block_format(j.key.format);
    let streamed = streamed_on() && streamed_id(base);
    let turn = !known && if streamed { s.checks % STREAMED_EVERY == 0 } else { s.checks % 8 == 1 };
    let depth = matches!(j.key.format, vk::Format::D32_SFLOAT | vk::Format::D32_SFLOAT_S8_UINT | vk::Format::D16_UNORM | vk::Format::R32_SFLOAT);
    let mode = if calm_mode() == 2 || block || (!depth && plan.range(0).1 >= CALM_PLAIN) { calm_mode() } else { 0 };
    // (The 80 stored shadow maps there, 320 MiB, change where the points do not show: read whole at that check.)
    let every = turn && !(streamed && block) && (mode != 1 || s.checks >= s.next_whole);
    let n = plan.parts();
    let written = |i: usize| -> bool {
        if whole {
            return true;
        }
        let (o, l) = plan.range(i);
        let (a, e) = (base + o, base + o + l);
        ranges.iter().any(|&(b, m)| b < e && a < b.saturating_add(m))
    };
    // (A part whose bytes were given up, `once_on`: not read before the title has committed all of it anew. Told of or not:
    // another image over the same memory tells of it at each of its checks, for want of a write watch.)
    // (Nor one of memory the title has freed, `freed`.)
    let some = (once_on() || freed_mode() != 0) && ::native::gpu::guest_blank(base, size);
    let lost = |i: usize| some && blank(base, plan, i);
    let real = |h: u64| h != NONE && h != UNMAPPED && h != ZEROED;
    let mut looked = Vec::new();
    if turn && !every {
        let all: Vec<usize> = (0..n).collect();
        let table = map_table(base, plan, &all);
        let _readers = Reads::new(5, base, plan, &all);
        let _at = ReaderAt::new(3);
        let mapped = mapped_now(&table, base, plan, &all);
        looked = vec![false; n];
        for i in (0..n).filter(|&i| !lost(i)) {
            let (o, l) = plan.range(i);
            looked[i] = !(real(s.hashes[i]) && mapped[i]) || sample(base + o, l as usize) != s.samples[i];
            LOOK_HITS.fetch_add((looked[i] && real(s.hashes[i])) as u64, Ordering::Relaxed);
        }
        LOOKS.fetch_add(1, Ordering::Relaxed);
    }
    let reads: Vec<usize> = (0..n).filter(|&i| every || s.hashes[i] == ZEROED || looked.get(i).copied().unwrap_or(false) || written(i)).filter(|&i| !lost(i)).collect();
    if reads.is_empty() {
        return None;
    }
    add(READ_PARTS, reads.len() as u64);
    let table = map_table(base, plan, &reads);
    let mut held = Held::new(&table, base, plan, &reads);
    let _at = ReaderAt::new(4);
    let mapped = held.mapped.clone();
    // (The points before the whole: a write between the two shows in the points at the next look.)
    let mut unseen = Vec::new();
    if mode != 0 {
        for (k, &i) in reads.iter().enumerate().filter(|&(k, _)| mapped[k]) {
            let (o, l) = plan.range(i);
            let v = sample(base + o, l as usize);
            unseen.push((k, v == s.samples[i]));
            s.samples[i] = v;
        }
    }
    let hs = held.hash();
    let mapped = held.mapped.clone();
    WHOLE_BYTES.fetch_add(reads.iter().zip(&mapped).filter(|(_, m)| **m).map(|(&i, _)| plan.range(i).1).sum(), Ordering::Relaxed);
    let kind = if block { 0 } else if depth { 1 } else if plan.range(0).1 >= CALM_PLAIN { 2 } else { 3 };
    for (_, &i) in reads.iter().enumerate().filter(|&(k, _)| mapped[k]) {
        let why = if written(i) { 2 } else if every { 0 } else { 1 };
        WHOLE_WHY[kind * 3 + why].fetch_add(plan.range(i).1, Ordering::Relaxed);
    }
    if most_on() {
        let mut m = MOST.lock();
        let e = m.get_or_insert_with(std::collections::HashMap::new).entry(base).or_insert_with(|| ([0; 2], 0, format!("{}x{}x{} {:?} of {}", j.key.width, j.key.height, j.key.layers, j.key.format, crate::engine::owner(base))));
        for (k, &i) in reads.iter().enumerate().filter(|&(k, _)| mapped[k]) {
            e.0[written(i) as usize] += plan.range(i).1;
            e.1 += (real(s.hashes[i]) && hs[k] != s.hashes[i]) as u64;
        }
    }
    // (A part that shows makes the next turn read the whole texture: only a change no part shows is missed.)
    let shown = unseen.iter().any(|&(k, same)| !same && real(s.hashes[reads[k]])) || !ranges.is_empty() || whole;
    for (k, same) in unseen {
        let i = reads[k];
        if same && !shown && every && real(s.hashes[i]) && hs[k] != s.hashes[i] && !written(i) {
            let m = LOOK_MISSES.fetch_add(1, Ordering::Relaxed);
            if m < 40 || s.calm >= CALM_AFTER {
                crate::info!("native textures: a change the points did not show: {:#x} {}x{}x{} {:?}, part {i} of {n} ({} bytes), check {}, calm {}", base, j.key.width, j.key.height, j.key.layers, j.key.format, plan.range(i).1, s.checks, s.calm);
            }
        }
    }
    // (A part not mapped now is left as it is; one the first fill zeroed is copied in once
    // mapped; one not hashed before only when written since the first fill read it.)
    let mut up = Vec::new();
    for (k, &i) in reads.iter().enumerate() {
        let (h, before) = (hs[k], s.hashes[i]);
        let changed = h != UNMAPPED
            && match before {
                ZEROED => true,
                NONE => written(i),
                _ => h != before,
            };
        if !(h == UNMAPPED && before == ZEROED) {
            s.hashes[i] = h;
        }
        if streamed_id(base) && written(i) {
            untold(base, i, true);
        }
        if changed {
            if real(before) && streamed_id(base) && !written(i) {
                untold(base, i, false);
            }
            if real(before) {
                let (told, id) = (written(i), crate::engine::owner(base + plan.range(i).0));
                if FOUND[id as usize][!told as usize].fetch_add(1, Ordering::Relaxed) < 12 && !told {
                    crate::info!("native textures: a change nobody told: {:#x} {}x{}x{} {:?} ({} levels), part {i} of {n}, {} of allocator {id}, check {}, {}", base, j.key.width, j.key.height, j.key.layers, j.key.format, j.key.levels, plan.range(i).1, s.checks, if every { "read whole" } else { "seen at the points" });
                }
            }
            if before == ZEROED {
                add(ZEROED_IN_BYTES, plan.packed(i));
            }
            up.push(i);
        }
    }
    if !up.is_empty() {
        (s.calm, s.next_whole) = (0, s.checks);
    } else if every {
        s.calm += 1;
        s.next_whole = s.checks + next_after(s.calm, block);
    }
    if up.is_empty() {
        return None;
    }
    let (mut parts, len) = lay_out(plan, up.iter().copied());
    let mut bytes = vec![0u8; len];
    let end = up.iter().map(|&i| plan.range(i)).map(|(o, l)| o + l).max().unwrap_or(0);
    // (In pieces too; a part unmapped between two of them is left as one not mapped at the start.)
    let at_of: Vec<usize> = up.iter().map(|i| reads.iter().position(|r| r == i).unwrap_or(0)).collect();
    let mut gone = Vec::new();
    let mut a = 0;
    while a < parts.len() {
        let (mut b, mut held_bytes) = (a, 0u64);
        while b < parts.len() && (b == a || held_bytes + plan.packed(parts[b].0) <= read_hold()) {
            held_bytes += plan.packed(parts[b].0);
            b += 1;
        }
        let there: Vec<(usize, usize)> = (a..b).filter(|&k| held.mapped[at_of[k]]).map(|k| parts[k]).collect();
        gone.extend((a..b).filter(|&k| !held.mapped[at_of[k]]).map(|k| parts[k].0));
        // SAFETY: as in `first_fill`: only the parts mapped now are read, under the guest-reader lock.
        let src = unsafe { std::slice::from_raw_parts(base as *const u8, end as usize) };
        detile_parts(plan, src, &there, &mut bytes);
        a = b;
        if a < parts.len() {
            held.pause();
        }
    }
    drop(held);
    if !gone.is_empty() {
        parts.retain(|p| !gone.contains(&p.0));
        for &i in &gone {
            s.hashes[i] = UNMAPPED;
        }
        up.retain(|i| !gone.contains(i));
        if parts.is_empty() {
            return None;
        }
    }
    add(CHANGED, up.len() as u64);
    add(AGAIN_BYTES, len as u64);
    Some(Ready { key: j.key, generation: j.generation, parts, bytes })
}

/// A `Ready`'s parts copied into `img` through the staging ring in pieces of at most `PIECE`
/// bytes, after the work recorded so far (the executor's flip).
pub fn apply(ex: &mut Exec, img: &NImage, plan: &Plan, r: &Ready) -> Result<(), String> {
    let t0 = std::time::Instant::now();
    let mut k = 0;
    while k < r.parts.len() {
        let from = r.parts[k].1;
        let mut j = k + 1;
        while j < r.parts.len() && r.parts[j].1 - from + plan.packed(r.parts[j].0) as usize <= PIECE {
            j += 1;
        }
        let to = if j < r.parts.len() { r.parts[j].1 } else { r.bytes.len() };
        let (at, ptr) = ex.staging_block((to - from) as u64)?;
        // SAFETY: the ring's `to - from` bytes, the executor's own until the copy below has run.
        unsafe { std::ptr::copy_nonoverlapping(r.bytes.as_ptr().add(from), ptr, to - from) };
        let regions: Vec<vk::BufferImageCopy> = r.parts[k..j].iter().map(|&(i, off)| plan.region(i, at + (off - from) as u64)).collect();
        ex.upload_regions(img, &regions)?;
        k = j;
    }
    add(APPLIED, 1);
    add(APPLY_US, t0.elapsed().as_micros() as u64);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What an image has of a texture's guest bytes puts them back as they were, but for the gaps between the tail's levels.
    #[test]
    fn a_textures_bytes_come_back_from_its_parts() {
        for (el, w, h, levels, layers, block) in [(4u32, 2048u32, 2048u32, 12u32, 1u32, true), (3, 1024, 512, 11, 2, true), (2, 300, 200, 1, 1, false)] {
            let l = tiling::layout(27, el, w, h, levels, block).expect("a layout");
            let size = l.size(layers);
            let plan = Plan { lay: Lay::D2(l), elem: 1 << el, block, layers, levels, first: 0, size };
            let src: Vec<u8> = (0..size).map(|i| (i.wrapping_mul(2654435761) >> 13) as u8 | 1).collect();
            let mut back = vec![0u8; size as usize];
            let e = plan.elem as usize;
            for i in 0..plan.parts() {
                let mut part = vec![0u8; plan.packed(i) as usize];
                plan.detile(&src, i, &mut part);
                plan.each(i, |at, n| back[at as usize..at as usize + e].copy_from_slice(&part[n..n + e]));
            }
            assert!(back.iter().zip(&src).all(|(b, s)| b == s || *b == 0));
            let lost = back.iter().filter(|b| **b == 0).count() as u64;
            let packed: u64 = (0..plan.parts()).map(|i| plan.packed(i)).sum();
            assert_eq!(lost, size - packed, "{w}x{h}");
        }
    }

    #[test]
    fn whole_reads_grow_rare_only_after_two_long_waits() {
        let at: Vec<u64> = (7..19).map(|c| next_after(c, true)).collect();
        assert_eq!(at, [8, 8, 32, 128, 256, 256, 512, 1024, 2048, 4096, 4096, 4096]);
        assert_eq!((next_after(9, false), next_after(40, false), next_after(400, true)), (32, 64, 4096));
    }

    #[test]
    fn a_hash_in_pieces_is_the_hash_of_the_whole() {
        let v: Vec<u8> = (0..300_007u32).map(|i| (i.wrapping_mul(2_654_435_761) >> 13) as u8).collect();
        for n in [0, 7, 32, 4096, 65_536, 65_600, 300_007] {
            let whole = hash(v.as_ptr() as u64, n);
            for piece in [4096, 65_536, 1 << 20] {
                let mut asked = 0;
                let h = hash_between(v.as_ptr() as u64, n, piece, || {
                    asked += 1;
                    true
                });
                assert_eq!(h, Some(whole), "{n} bytes by {piece}");
                assert_eq!(asked, n.saturating_sub(1) / piece, "{n} bytes by {piece}: pauses");
            }
        }
        assert_eq!(hash_between(v.as_ptr() as u64, 65_600, 4096, || false), None);
    }
}
