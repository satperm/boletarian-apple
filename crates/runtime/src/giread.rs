//! The title's GI scene reads back what its GPU programs counted three frames before and trusts it.
//! `GIScene::ReadbackOcclusionResults` (eboot+0x9a4330) walks `count` 8-byte results from a copy of
//! 0x1008 bytes, and eboot+0x9a3e10 stores a value at each result's own index. Counts of 0x700000,
//! 0x3f2f5975 and 0x3f800000 were met there (a crash at the first page past the copy, 3 of ~140
//! runs), so both are checked before use, and what was met is logged: where such a buffer comes
//! from is not known yet.

use std::sync::atomic::{AtomicU64, Ordering};

/// Bad occlusion counts, bad area indices and bad collision pairs met.
static BAD: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];

/// The first use of each check, logged once: the lifted code calls them only when it was lifted with
/// their places.
static SEEN: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];
fn seen(which: usize, what: impl FnOnce() -> String) {
    if SEEN[which].load(Ordering::Relaxed) == 0 && SEEN[which].swap(1, Ordering::Relaxed) == 0 {
        crate::info!("GPU readback: checked from now on: {}", what());
    }
}

fn note(which: usize, what: impl FnOnce() -> String) {
    let n = BAD[which].fetch_add(1, Ordering::Relaxed) + 1;
    if n <= 8 || n.is_power_of_two() {
        crate::warn!("GPU readback: {} (met {n} times)", what());
    }
}

/// eboot+0x9a4449: the copy at rax, r12d its bytes; its first dword counts the results after the
/// first 8 bytes. A count they cannot hold becomes 0 (as before any result).
pub extern "C" fn occlusion_hook(regs: *const u64, _arg: u32) {
    let (p, bytes) = unsafe { (*regs as *mut u32, *regs.add(12) as u32) };
    if p.is_null() || bytes < 8 {
        return;
    }
    let count = unsafe { p.read() };
    seen(0, || format!("{count} occlusion results in {bytes:#x} bytes"));
    if count as u64 * 8 + 8 <= bytes as u64 {
        return;
    }
    let words: Vec<u32> = (0..12.min(bytes as usize / 4)).map(|i| unsafe { p.add(i).read() }).collect();
    note(0, || format!("{count:#x} occlusion results in {bytes:#x} bytes: passed over; it starts {words:x?}"));
    unsafe { p.write(0) };
}

/// eboot+0x9a3f5b: the records at rsi (16 dwords each: the index at 14, 0 ends them; the value at
/// 15), ebx their dwords in all, the array the vector at r13+0x2D0. An index past the array ends them.
pub extern "C" fn areas_hook(regs: *const u64, _arg: u32) {
    let (p, words, scene) = unsafe { (*regs.add(6) as *mut u32, *regs.add(3) as u32 as usize, *regs.add(13)) };
    if p.is_null() || scene == 0 {
        return;
    }
    let (from, to) = unsafe { (*((scene + 0x2d0) as *const u64), *((scene + 0x2d8) as *const u64)) };
    let len = to.saturating_sub(from) / 4;
    seen(1, || format!("areas' records of {words} dwords, {len} areas"));
    for at in (0..words.saturating_sub(15)).step_by(16) {
        let i = unsafe { p.add(at + 14).read() };
        if i == 0 {
            return;
        }
        if i as u64 >= len {
            let rec: Vec<u32> = (0..16).map(|k| unsafe { p.add(at + k).read() }).collect();
            note(1, || format!("an area's index {i:#x} past the {len} there are, record {}: passed over; it is {rec:x?}", at / 16));
            unsafe { p.add(at + 14).write(0) };
            return;
        }
    }
}

/// eboot+0xa2e731, in "Collision Narrowphase" (eboot+0xa2e6f0): the GPU broadphase's list at rbx + rcx:
/// its count at 0x8000 (at most 0x400 used), then a dword each: a mesh's index in its group (16
/// bits), the group (8), a tag (8). The groups' table at [rdx+0x50]; a group's instances at +0xE0
/// (a component's index, 24 bits, and a part, 8), its components at +0xB0. The title follows them to
/// a resource and marks it used, with no test: four crashes of the kind (2026-12-19 to 23, two at a
/// level's change). Entries that lead nowhere are taken out of the list.
pub extern "C" fn pairs_hook(regs: *const u64, _arg: u32) {
    use crate::gpu::cp::guest_readable;
    let (list, scene) = unsafe { (*regs.add(3) + (*regs.add(1) & 0xffff_ffff) + 0x8000, *regs.add(2)) };
    if !guest_readable(list, 0x1004) || !guest_readable(scene, 0x60) {
        return;
    }
    SCENE.store(scene, Ordering::Relaxed);
    let p = list as *mut u32;
    let count = unsafe { p.read_volatile() };
    seen(2, || format!("{count} collision pairs"));
    if count == 0 {
        return;
    }
    // (The 16 KiB pages found readable in this call: the list's neighbours share them.)
    let mut pages = [u64::MAX; 64];
    let mut get = |a: u64| -> Option<u64> {
        if a & 3 != 0 {
            return None;
        }
        for q in [a >> 14, (a + 7) >> 14] {
            let slot = &mut pages[(q % 64) as usize];
            if *slot != q {
                if !guest_readable(q << 14, 8) {
                    return None;
                }
                *slot = q;
            }
        }
        Some(unsafe { (a as *const u64).read_unaligned() })
    };
    let table = unsafe { ((scene + 0x50) as *const u64).read() };
    let mut leads = |id: u32| -> Option<()> {
        let group = get(table + (id >> 16 & 0xff) as u64 * 8)?;
        let (instances, components) = (get(group + 0xe0)?, get(group + 0xb0)?);
        let x = get(instances + (id & 0xffff) as u64 * 4)? as u32;
        let component = get(components + (x & 0xff_ffff) as u64 * 8)?;
        let body = get(component + 0x20)?;
        let resource = get(body + 0x30 + (x >> 24) as u64 * 0x48)?;
        // (The resource's data and its class: an object, whose table of functions is the title's.)
        let (data, object) = (get(resource + 0x20)?, get(resource + 0x28)?);
        get(data + 0x3d4)?;
        let class = get(object)?;
        (0x8_0000_0000..0x8_1000_0000).contains(&class).then_some(())
    };
    let n = count.min(0x400) as usize;
    let mut kept = 0;
    let mut bad = None;
    for i in 0..n {
        let id = unsafe { p.add(1 + i).read_volatile() };
        if leads(id).is_none() {
            bad.get_or_insert((i, id));
            continue;
        }
        if kept != i {
            unsafe { p.add(1 + kept).write_volatile(id) };
        }
        kept += 1;
    }
    if let Some((i, id)) = bad {
        // (The label the title waited for: at +0x180 of the frame's data, +0x118 of the caller's
        // second argument, which is in one of the registers eboot+0xa2e6f0 saved.)
        let (rbp, own) = unsafe { (*regs.add(5), *regs.add(14)) };
        let mut label = String::new();
        for k in [8u64, 0x10, 0x18, 0x20, 0x28] {
            let v = unsafe { ((rbp - k) as *const u64).read() };
            if v != own && v & 7 == 0 && guest_readable(v, 0x120) {
                let l = unsafe { ((v + 0x118) as *const u64).read() } + 0x180;
                if l & 7 == 0 && guest_readable(l, 8) {
                    label += &format!("; label {l:#x} = {:#x}: {}", unsafe { (l as *const u64).read_volatile() }, crate::gpu::cp::release_story(l) + &::native::gpu::alias_story(l).map(|s| format!(" [{s}]")).unwrap_or_default());
                }
            }
        }
        let before = unsafe { p.read_volatile() };
        std::thread::sleep(std::time::Duration::from_millis(3));
        let after = unsafe { p.read_volatile() };
        label += &crate::native_rt::exec::writers_note(list);
        label += &format!("; the count {count:#x}, then {before:#x}, 3 ms later {after:#x}");
        let words: Vec<u32> = (0..12).map(|k| unsafe { p.add(k).read_volatile() }).collect();
        note(2, || format!("{} of {count:#x} collision pairs lead nowhere, the first {i}: {id:#x}: left out; the list at {list:#x} starts {words:x?}{}{label}", n - kept, ::native::gpu::alias_story(list).map(|s| format!("; {s}")).unwrap_or_default()));
        unsafe { p.write_volatile(kept as u32) };
    }
}

/// The render scene last seen by `pairs_hook`: one of two (a frame each), 0xF0 bytes apart.
static SCENE: AtomicU64 = AtomicU64::new(0);

/// `DS_TEST_SCENE=<every frames>` (a test): the lengths of the render scene's lists, to see what
/// grows with the levels loaded. Once a frame on the title's main thread.
pub fn log_scene() {
    static EVERY: std::sync::OnceLock<u64> = std::sync::OnceLock::new();
    static N: AtomicU64 = AtomicU64::new(0);
    let every = *EVERY.get_or_init(|| std::env::var("DS_TEST_SCENE").ok().and_then(|v| v.parse().ok()).unwrap_or(0));
    let scene = SCENE.load(Ordering::Relaxed);
    if every == 0 || scene == 0 || N.fetch_add(1, Ordering::Relaxed) % every != 0 {
        return;
    }
    let rd = |a: u64| if a & 7 == 0 && crate::gpu::cp::guest_readable(a, 8) { unsafe { (a as *const u64).read_volatile() } } else { 0 };
    let mut out = String::new();
    for k in 0..30u64 {
        let (a, b) = (rd(scene + 8 * k), rd(scene + 8 * k + 8));
        if a > 0x1_0000_0000 && b >= a && b - a < 64 << 20 {
            out += &format!(" +{:#x}:{}", 8 * k, b - a);
        } else if a < 0x1_0000_0000 && a != 0 {
            out += &format!(" +{:#x}={a}", 8 * k);
        }
    }
    // (The groups in use, and the last.)
    let t = rd(scene + 0x50);
    let used: Vec<u64> = (0..256).filter(|&g| { let x = rd(t + 8 * g); x > 0x1_0000_0000 && rd(x + 0xb0) != 0 }).collect();
    crate::info!("the render scene:{out}; {} groups, the last {:?}", used.len(), used.last());
}

/// Status line (empty while nothing bad was met).
pub fn status() -> String {
    let [a, b, c] = [0, 1, 2].map(|i: usize| BAD[i].load(Ordering::Relaxed));
    if a + b + c == 0 { String::new() } else { format!("    GPU results passed over: {a} GI occlusion counts, {b} GI area indices, {c} collision lists\n") }
}
