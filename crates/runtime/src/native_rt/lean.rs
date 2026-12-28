//! Which images need writes by shaders or views of another format (`image-needs2.txt`, by address and
//! shape). Metal gives up its own lossless compression of an image made for either: a colour target
//! is then stored in 2-4 times the time and read in 2-5 times (M3 Max, 2026-12-23). An image is made
//! without both (`NImage::lean`) unless it has needed them before or it is about to be written so; one that turns out to need them is made again with
//! its content (`Reg::unlean`). `DS_NATIVE_LEAN=0`: every image with both, as before.
//!
//! A need is forgotten: the title gives the same address and shape to other uses in other levels, and
//! needs kept for good over levels and sessions left ever fewer images compressed (1-1 with the file of
//! months of play: 18.8 ms a frame, with none: 18.5, 2026-12-27). What sessions before needed is not
//! used, and an image made again `FORGET` after its last need is tried without, until it has needed
//! them `TRIES` times. `DS_NATIVE_LEAN_KEPT=1`: kept for good, as before.

use crate::gpu::images::ImageKey;
use std::collections::HashMap;
use std::io::Write;
use std::sync::{Mutex, OnceLock};

type Shape = (i32, u32, u32, u32, u32);

const FORGET: std::time::Duration = std::time::Duration::from_secs(60);
const TRIES: u32 = 3;

#[derive(Default)]
struct Table {
    /// By address and shape, as the sessions before left it and this one adds to it.
    at: HashMap<(u64, Shape), bool>,
    /// By shape alone: how many of its addresses have needed them, and how many have not. An address
    /// not seen before goes by the most of them: were one enough, every level played would leave
    /// fewer images compressed.
    of: HashMap<Shape, [u32; 2]>,
    /// When an address and shape needed them last, and how many times it was found to (`FORGET`).
    needed: HashMap<(u64, Shape), (std::time::Instant, u32)>,
    file: Option<std::fs::File>,
}

pub fn on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| cfg!(target_os = "macos") && std::env::var("DS_NATIVE_LEAN").ok().as_deref() != Some("0"))
}

fn kept() -> bool {
    static KEPT: OnceLock<bool> = OnceLock::new();
    *KEPT.get_or_init(|| std::env::var("DS_NATIVE_LEAN_KEPT").ok().as_deref() == Some("1"))
}

/// Images with a storage T# registered need them, used or not (`DS_NATIVE_LEAN=ts`).
pub fn by_ts() -> bool {
    static BY: OnceLock<bool> = OnceLock::new();
    *BY.get_or_init(|| std::env::var("DS_NATIVE_LEAN").ok().as_deref() == Some("ts"))
}

fn table() -> &'static Mutex<Table> {
    static T: OnceLock<Mutex<Table>> = OnceLock::new();
    T.get_or_init(|| {
        let path = super::native_cache().join(if by_ts() { "image-needs.txt" } else { "image-needs2.txt" });
        let text = std::fs::read_to_string(&path).unwrap_or_default();
        let mut t = Table::default();
        for l in text.lines().filter(|_| kept()) {
            let v: Vec<u64> = l.split_whitespace().filter_map(|x| x.strip_prefix("0x").map_or_else(|| x.parse().ok(), |h| u64::from_str_radix(h, 16).ok())).collect();
            let [need, base, f, w, h, layers, levels] = v[..] else { continue };
            let s = (f as i32, w as u32, h as u32, layers as u32, levels as u32);
            *t.at.entry((base, s)).or_default() |= need != 0;
        }
        for (&(_, s), &need) in &t.at {
            t.of.entry(s).or_default()[!need as usize] += 1;
        }
        // (Addresses of images made late differ from session to session: the file started anew once
        // it is long, a line an image, the shapes learned again.)
        let long = text.lines().count() > 50_000;
        t.file = std::fs::OpenOptions::new().create(true).append(!long).write(true).truncate(long).open(&path).ok();
        crate::info!("native exec: images' needs of other formats and storage: {} known by address, {} shapes, {} of them need them", t.at.len(), t.of.len(), t.of.values().filter(|n| n[0] > n[1]).count());
        Mutex::new(t)
    })
}

fn shape(k: &ImageKey) -> Shape {
    (k.format.as_raw(), k.width, k.height, k.layers, k.levels)
}

fn write(t: &mut Table, k: &ImageKey, need: bool) {
    let s = shape(k);
    if let Some(f) = t.file.as_mut() {
        let _ = writeln!(f, "{} {:#x} {} {} {} {} {}", need as u8, k.base, s.0, s.1, s.2, s.3, s.4);
    }
}

/// A film's picture: its brightness (R8_UINT) or its colours (R8G8_UINT). Bink writes every frame of a film
/// into two of these in turn, by a shader, each built from the one before. One made lean was made again at its first
/// write, while the index the next frame reads it by stayed on the old image for 2-3 frames (`Reg::views_stale`):
/// that frame, and all after it, were built from what the memory held before, another film broken off or nothing
/// (the menu's picture in blocks on the M5 Pro, 2026-12-27; the green film of a first benchmark).
/// `DS_NATIVE_LEAN_FILMS=1`: lean as any other.
fn film_plane(k: &ImageKey) -> bool {
    static OLD: OnceLock<bool> = OnceLock::new();
    matches!(k.format, ash::vk::Format::R8_UINT | ash::vk::Format::R8G8_UINT) && !*OLD.get_or_init(|| std::env::var("DS_NATIVE_LEAN_FILMS").ok().as_deref() == Some("1"))
}

/// Whether an image of `k` about to be made is made lean; small ones never are.
pub fn lean(k: &ImageKey) -> bool {
    if !on() || k.ty3d || u64::from(k.width) * u64::from(k.height) < 256 * 256 || film_plane(k) {
        return false;
    }
    let mut t = table().lock().unwrap_or_else(|e| e.into_inner());
    let s = shape(k);
    if let Some(&need) = t.at.get(&(k.base, s)) {
        let old = need && !kept() && t.needed.get(&(k.base, s)).is_some_and(|&(at, n)| n < TRIES && at.elapsed() >= FORGET);
        return !need || old;
    }
    t.at.insert((k.base, s), false);
    write(&mut t, k, false);
    let n = t.of.entry(s).or_default();
    let lean = n[0] <= n[1];
    n[1] += 1;
    lean
}

/// An image of `k` needs them.
pub fn note_need(k: &ImageKey) {
    if !on() {
        return;
    }
    let mut t = table().lock().unwrap_or_else(|e| e.into_inner());
    let s = shape(k);
    let was = t.at.insert((k.base, s), true);
    let now = std::time::Instant::now();
    let e = t.needed.entry((k.base, s)).or_insert((now, 0));
    // (Found again: a need after `FORGET` without one. Those of one stretch of use count once.)
    if e.1 == 0 || e.0.elapsed() >= FORGET {
        e.1 += 1;
    }
    e.0 = now;
    if was != Some(true) {
        let n = t.of.entry(s).or_default();
        n[0] += 1;
        if was == Some(false) {
            n[1] = n[1].saturating_sub(1);
        }
        write(&mut t, k, true);
    }
}

/// Two formats Metal views as each other without asking: the same, or the same but for sRGB.
pub fn same_but_srgb(a: ash::vk::Format, b: ash::vk::Format) -> bool {
    use ash::vk::Format as F;
    let plain = |f| match f {
        F::R8G8B8A8_SRGB => F::R8G8B8A8_UNORM,
        F::B8G8R8A8_SRGB => F::B8G8R8A8_UNORM,
        F::R8G8_SRGB => F::R8G8_UNORM,
        F::R8_SRGB => F::R8_UNORM,
        f => f,
    };
    plain(a) == plain(b)
}
