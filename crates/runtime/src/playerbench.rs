//! The launcher's benchmark (macOS, `DS_PLAYER_BENCH=<report file>`): the game goes to the same few places on every Mac by
//! its own automation (the commands of its `misc/automation` scripts), stands there without input, and the time of every
//! frame, the GPU's and the processor's work and the memory are measured at each. The report is a JSON file for the
//! launcher, which makes a text of it (`launcher-mac/Model/Benchmark.swift`). The player's saves have no part in it: the
//! launcher gives the run a home of its own, with the player's prepared shaders.
//!
//! `--check-game <folder>`: what the launcher asks about a game folder, as lines `<name> = <value>`.

use parking_lot::Mutex;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::Relaxed};

/// The GPU's busy time so far (ns), the draws and the dispatches, kept by the native executor at each flip.
pub static GPU_BUSY_NS: AtomicU64 = AtomicU64::new(0);

/// A place: its name and the level. The hero stands where the level begins, or at `at` (x, y, z and the way it looks) where the
/// title's own beginning is no place to stand: 1-3's has no floor (the hero fell, died and stood in 1-1), 4-2's lies in
/// the rock, the camera in another part of it each time (the GPU's 8.8 to 13 ms there from run to run, 2026-12-28).
struct Place {
    name: &'static str,
    level: &'static str,
    at: Option<(f32, f32, f32, f32)>,
}

const PLACES: [Place; 17] = [
    Place { name: "The Nexus", level: "0 1", at: None },
    Place { name: "Boletaria 1-1", level: "1 1", at: None },
    Place { name: "Boletaria 1-2", level: "1 2", at: None },
    Place { name: "Boletaria 1-3", level: "1 3", at: Some((55.47, 61.77, 530.35, 113.9)) },
    Place { name: "Boletaria 1-4", level: "1 4", at: None },
    Place { name: "Stonefang 2-1", level: "2 1", at: None },
    Place { name: "Stonefang 2-2", level: "2 2", at: None },
    Place { name: "Stonefang 2-3", level: "2 3", at: None },
    Place { name: "Latria 3-1", level: "3 1", at: None },
    Place { name: "Latria 3-2", level: "3 2", at: None },
    Place { name: "Latria 3-3", level: "3 3", at: None },
    Place { name: "Shrine of Storms 4-1", level: "4 1", at: None },
    Place { name: "Shrine of Storms 4-2", level: "4 2", at: Some((3.71, 5.37, -398.89, 31.1)) },
    Place { name: "Shrine of Storms 4-3", level: "4 3", at: None },
    Place { name: "Valley of Defilement 5-1", level: "5 1", at: None },
    Place { name: "Valley of Defilement 5-2", level: "5 2", at: None },
    Place { name: "Valley of Defilement 5-3", level: "5 3", at: None },
];

const SETTLE_S: u32 = 4;
const MEASURE_S: u32 = 10;

/// The title's settings for the run: no logos, cutscenes or notices, and the script.
pub const TITLE_ARGS: &str = " +cp11_debug_skipSplashScreens=1 +cp11_cutscenes_skip_all=1 +cp11_debug_skipAutoSaveInfoDialog=1 +cp11_networking_skipNetworkCheckStep=1 +automate_loadfile=#/playerbench.txt +automate_go";

fn report_file() -> Option<PathBuf> {
    std::env::var_os("DS_PLAYER_BENCH").filter(|v| !v.is_empty()).map(PathBuf::from)
}

pub fn wanted() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| report_file().is_some())
}

/// (`waitForLevelLoading` first: with no level loaded it waits, so the places begin once the new hero is in the game.)
fn script() -> String {
    let mut s = String::from("wait 3.0\nwaitForLevelLoading\nwaitForResourceLoading\n+cp11_characters_playerNoDead 1\n+cp11_characters_playerNoDamage 1\n+cp11_characters_playerNoHit 1\n");
    for (i, p) in PLACES.iter().enumerate() {
        s += &format!("print \"dsport-control: playerbench goes {i}\"\n+cp11_loadLevel {}\nwait 3.0\nwaitForLevelLoading\nwaitForResourceLoading\n", p.level);
        if let Some((x, y, z, w)) = p.at {
            s += &format!("+SetPlayerPos posX={x} posY={y} posZ={z} eulerX=0 eulerY={w} eulerZ=0 camEulerX=-5 camEulerY={w} camEulerZ=0\nwait 1.0\nwaitForResourceLoading\n");
        }
        s += &format!("wait {SETTLE_S}.0\nprint \"dsport-control: playerbench begin {i}\"\nwait {MEASURE_S}.0\nprint \"dsport-control: playerbench end {i}\"\nwait 0.2\n");
    }
    s += "print \"dsport-control: playerbench done\"\n";
    s
}

/// Before the title reads its command line: the script in its place, and a hero when the run's home has none (a level
/// loads only with one).
pub fn start(paths: &dsconfig::paths::Paths) {
    if !wanted() {
        return;
    }
    let devlog = paths.runtime().join("devlog");
    match std::fs::create_dir_all(&devlog).and_then(|_| std::fs::write(devlog.join("playerbench.txt"), script())) {
        Ok(()) => crate::info!("benchmark: {} places, {MEASURE_S} s each", PLACES.len()),
        Err(e) => crate::error!("benchmark: the script was not written into {}: {e}", devlog.display()),
    }
    if has_hero(&paths.saves(), 4) {
        return;
    }
    progress(&format!("0 {} Making a hero", PLACES.len()));
    let _ = std::thread::Builder::new().name("benchmark-hero".into()).spawn(|| {
        crate::log::set_thread_name("benchmark-hero");
        match new_hero() {
            Ok(()) => crate::info!("benchmark: the hero is made"),
            Err(at) => {
                crate::error!("benchmark: no hero was made: {at} ({})", crate::uistate::report());
                progress(&format!("failed The benchmark could not get past the game's menus ({at})."));
                crate::quit::REQUESTED.store(true, std::sync::atomic::Ordering::SeqCst);
            }
        }
    });
}

fn has_hero(dir: &std::path::Path, depth: u32) -> bool {
    std::fs::read_dir(dir).is_ok_and(|d| d.flatten().any(|e| e.file_name().to_string_lossy().contains("PlayerProfile") || (depth > 0 && e.path().is_dir() && has_hero(&e.path(), depth - 1))))
}

/// The screens from the first start to the game: the language, the brightness, the voices, the film, the title, the main
/// menu, the body, the hero with a name, the film of the prologue. Each step is taken by the title's own menu stack.
fn new_hero() -> Result<(), &'static str> {
    use crate::uistate::{menu_depth, top_scene};
    let sleep = |ms: u64| std::thread::sleep(std::time::Duration::from_millis(ms));
    let press = |b: &str, ms: u64| {
        let _ = crate::input::press_for(b, std::time::Duration::from_millis(ms));
        sleep(ms);
    };
    let until = |secs: u64, f: &dyn Fn() -> bool| {
        let t = std::time::Instant::now();
        while !f() {
            if t.elapsed().as_secs() >= secs {
                return false;
            }
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
        true
    };
    if !until(180, &|| crate::gpu::FRAMES.load(Relaxed) > 0 && menu_depth().is_some_and(|n| n > 0)) {
        return Err("the first screen");
    }
    // A scene that has stood on top for `ms` (its fade done, its buttons taken).
    let settled = |ms: u64| {
        let (mut was, mut since) = (top_scene(), std::time::Instant::now());
        let t = std::time::Instant::now();
        while since.elapsed().as_millis() < ms as u128 && t.elapsed().as_secs() < 20 {
            std::thread::sleep(std::time::Duration::from_millis(50));
            let top = top_scene();
            if top != was || top.is_none() {
                (was, since) = (top, std::time::Instant::now());
            }
        }
        was
    };
    // Up to the choice of the body, the second scene on the stack: a press moves on from every screen but the film, which
    // wants a long one. (`>=`: on a fast Mac a press meant for the main menu can take the body's choice too.)
    let deep = |n: u64| menu_depth().is_some_and(|d| d >= n);
    let (mut same, mut tries) = (0, 0);
    while !deep(2) {
        let was = settled(800);
        if deep(2) {
            break;
        }
        crate::info!("benchmark: the hero: past a screen ({:?} deep, {tries} presses so far)", menu_depth());
        press("cross", if same >= 2 { 6000 } else { 200 });
        let moved = until(3, &|| top_scene() != was || deep(2));
        same = if moved || same >= 2 { 0 } else { same + 1 };
        tries += 1;
        if tries > 40 {
            return Err("the main menu");
        }
    }
    for _ in 0..5 {
        settled(1500);
        if deep(3) {
            break;
        }
        press("cross", 200);
        until(5, &|| deep(3));
    }
    if !deep(3) {
        return Err("the choice of the body");
    }
    // The hero's menu: the name first (`DS_IME_TEXT`), six entries below it "Finalise".
    settled(3000);
    let named = || crate::hle::libs::ime_dialog::entered() > 0;
    for _ in 0..10 {
        if named() {
            break;
        }
        press("cross", 200);
        until(3, &named);
    }
    if !named() {
        return Err("the hero's name");
    }
    sleep(1500);
    for _ in 0..6 {
        press("down", 60);
        sleep(700);
    }
    press("cross", 200);
    if !until(15, &|| menu_depth() == Some(1)) {
        return Err("the hero's menu");
    }
    sleep(3000);
    for _ in 0..10 {
        press("cross", 6000);
        if until(3, &|| menu_depth() == Some(0)) {
            return Ok(());
        }
    }
    Err("the film of the prologue")
}

/// The counters of the process at one moment.
#[derive(Clone, Default)]
struct Now {
    us: u64,
    gpu_ns: u64,
    cpu_ns: u64,
    energy_nj: u64,
    footprint: u64,
    threads: std::collections::HashMap<u64, (String, u64)>,
}

#[derive(Default)]
struct Scene {
    place: usize,
    from: Now,
    flips: Vec<u64>,
    peak: u64,
}

struct Done {
    place: usize,
    json: String,
}

static MEASURING: AtomicBool = AtomicBool::new(false);
static SCENE: Mutex<Option<Scene>> = Mutex::new(None);
static DONE: Mutex<Vec<Done>> = Mutex::new(Vec::new());
static START: Mutex<Option<(u64, u64)>> = Mutex::new(None);

/// How much of its memory the Mac has left to give, in per cent (0 elsewhere).
pub fn memory_left() -> u32 {
    sys::memory_left()
}

/// A flip shown at `us` (process time).
pub fn note_flip(us: u64) {
    if MEASURING.load(Relaxed) {
        if let Some(s) = SCENE.lock().as_mut() {
            s.flips.push(us);
        }
    }
}

/// `dsport-control: playerbench <what>` of the script.
pub fn command(what: &str) {
    if !wanted() {
        return;
    }
    let (verb, n) = what.split_once(' ').map_or((what, 0), |(v, n)| (v, n.trim().parse::<usize>().unwrap_or(0)));
    let name = PLACES.get(n).map_or("?", |p| p.name);
    match verb {
        "goes" => {
            let mut s = START.lock();
            if s.is_none() {
                *s = Some((sys::swap_used(), sys::thermal()));
            }
            crate::info!("benchmark: to {name} ({} of {})", n + 1, PLACES.len());
            progress(&format!("{} {} {name}", n + 1, PLACES.len()));
        }
        "begin" => {
            *SCENE.lock() = Some(Scene { place: n, from: now(), ..Scene::default() });
            MEASURING.store(true, Relaxed);
            // (The footprint's peak while the place is measured.)
            let _ = std::thread::Builder::new().name("benchmark".into()).spawn(|| {
                while MEASURING.load(Relaxed) {
                    let f = sys::usage().2;
                    if let Some(s) = SCENE.lock().as_mut() {
                        s.peak = s.peak.max(f);
                    }
                    std::thread::sleep(std::time::Duration::from_millis(500));
                }
            });
        }
        "end" => {
            MEASURING.store(false, Relaxed);
            let to = now();
            let Some(s) = SCENE.lock().take() else { return };
            let json = scene_json(&s, &to);
            crate::info!("benchmark: {name}: {json}");
            DONE.lock().push(Done { place: s.place, json });
        }
        "done" => {
            write_report();
            crate::quit::REQUESTED.store(true, std::sync::atomic::Ordering::SeqCst);
        }
        _ => {}
    }
}

/// The launcher's line of what is under way, beside the report.
fn progress(line: &str) {
    if let Some(f) = report_file() {
        let _ = std::fs::write(f.with_extension("progress"), line);
    }
}

fn now() -> Now {
    let (cpu_ns, energy_nj, footprint) = sys::usage();
    Now { us: crate::hle::kernel::time::process_time_us(), gpu_ns: GPU_BUSY_NS.load(Relaxed), cpu_ns, energy_nj, footprint, threads: sys::threads() }
}

fn quoted(s: &str) -> String {
    let mut o = String::from("\"");
    for c in s.chars() {
        match c {
            '"' | '\\' => {
                o.push('\\');
                o.push(c);
            }
            c if (c as u32) < 0x20 => o.push(' '),
            c => o.push(c),
        }
    }
    o + "\""
}

/// The times between the flips, sorted, in ms.
fn times(flips: &[u64]) -> Vec<f64> {
    let mut v: Vec<f64> = flips.windows(2).map(|w| w[1].saturating_sub(w[0]) as f64 / 1e3).filter(|d| *d > 0.0).collect();
    v.sort_by(f64::total_cmp);
    v
}

fn at(v: &[f64], share: f64) -> f64 {
    v.get(((v.len().max(1) - 1) as f64 * share).round() as usize).copied().unwrap_or(0.0)
}

/// The mean rate over the slowest `share` of the frames.
fn low(v: &[f64], share: f64) -> f64 {
    let k = ((v.len() as f64 * share).ceil() as usize).clamp(1, v.len().max(1));
    let s: f64 = v.iter().rev().take(k).sum();
    if s > 0.0 { 1e3 * k as f64 / s } else { 0.0 }
}

fn scene_json(s: &Scene, to: &Now) -> String {
    let (a, v) = (&s.from, times(&s.flips));
    let secs = to.us.saturating_sub(a.us).max(1) as f64 / 1e6;
    let n = s.flips.len().max(1) as f64;
    let span = s.flips.first().zip(s.flips.last()).map_or(0.0, |(f, l)| (l - f) as f64 / 1e6);
    let fps = if span > 0.0 { (n - 1.0) / span } else { 0.0 };
    let gpu_ms = to.gpu_ns.saturating_sub(a.gpu_ns) as f64 / 1e6;
    let mut th: Vec<(String, f64)> = to.threads.iter().map(|(id, (name, t))| (name.clone(), t.saturating_sub(a.threads.get(id).map_or(0, |x| x.1)) as f64 / secs / 1e7)).filter(|x| x.1 >= 1.0).collect();
    th.sort_by(|x, y| y.1.total_cmp(&x.1));
    th.truncate(6);
    let th: Vec<String> = th.iter().map(|(n, p)| format!("{{\"name\": {}, \"percent\": {p:.0}}}", quoted(n))).collect();
    let over = |ms: f64| v.iter().filter(|d| **d > ms).count();
    format!(
        "{{\"place\": {}, \"seconds\": {secs:.1}, \"frames\": {}, \"fps\": {fps:.2}, \"low1\": {:.1}, \"low01\": {:.1}, \"p50\": {:.2}, \"p95\": {:.2}, \"p99\": {:.2}, \"max\": {:.1}, \"over33\": {}, \"over50\": {}, \"gpu_ms\": {:.2}, \"gpu_busy\": {:.0}, \"cpu_cores\": {:.1}, \"cpu_watts\": {:.1}, \"footprint_mb\": {}, \"threads\": [{}]}}",
        quoted(PLACES.get(s.place).map_or("?", |p| p.name)),
        s.flips.len(),
        low(&v, 0.01),
        low(&v, 0.001),
        at(&v, 0.5),
        at(&v, 0.95),
        at(&v, 0.99),
        v.last().copied().unwrap_or(0.0),
        over(33.4),
        over(50.0),
        gpu_ms / n,
        gpu_ms / secs / 10.0,
        to.cpu_ns.saturating_sub(a.cpu_ns) as f64 / secs / 1e9,
        to.energy_nj.saturating_sub(a.energy_nj) as f64 / secs / 1e9,
        s.peak.max(to.footprint) >> 20,
        th.join(", ")
    )
}

fn write_report() {
    let Some(f) = report_file() else { return };
    let mut d = std::mem::take(&mut *DONE.lock());
    d.sort_by_key(|x| x.place);
    let (swap0, therm0) = START.lock().unwrap_or((0, 0));
    let scenes: Vec<String> = d.into_iter().map(|x| format!("    {}", x.json)).collect();
    let text = format!(
        "{{\n  \"version\": 1,\n  \"places\": {},\n  \"swap_before_mb\": {},\n  \"swap_after_mb\": {},\n  \"thermal_before\": {therm0},\n  \"thermal_after\": {},\n  \"pressure\": {},\n  \"scenes\": [\n{}\n  ]\n}}\n",
        PLACES.len(),
        swap0 >> 20,
        sys::swap_used() >> 20,
        sys::thermal(),
        sys::pressure(),
        scenes.join(",\n")
    );
    let tmp = f.with_extension("tmp");
    match std::fs::write(&tmp, text).and_then(|_| std::fs::rename(&tmp, &f)) {
        Ok(()) => crate::info!("benchmark: the report is in {}", f.display()),
        Err(e) => crate::error!("benchmark: the report was not written into {}: {e}", f.display()),
    }
}

/// `--check-game <folder>`: the game's id, version and region, whether its executable is the one the port is made for, and
/// a key of the code the native library is made from. Or `problem = <what to tell the player>`.
pub fn check_game(dir: &str) -> i32 {
    let g = match dsconfig::game::check(std::path::Path::new(dir)) {
        Ok(g) => g,
        Err(e) => {
            println!("problem = {}", e.to_string().replace('\n', " ").replace('\\', "/"));
            return 1;
        }
    };
    println!("app = {}\nid = {}\nversion = {}", g.app.display(), g.id, g.version);
    if let Some(r) = dsconfig::game::release_region(&g.id) {
        println!("region = {r}");
    }
    match dsconfig::game::code_sha256(&g) {
        Ok(h) if dsconfig::game::CODE_SHA256.contains(&h.as_str()) => {}
        Ok(h) => {
            println!("problem = The game's eboot.bin is not the one of version {}: this port is made for that one alone. The copy may be of another version, changed or damaged. (Its code's SHA-256: {h})", dsconfig::game::VERSION);
            return 1;
        }
        Err(e) => {
            println!("problem = The game's eboot.bin could not be read ({}).", e.replace('\n', " "));
            return 1;
        }
    }
    let mut h = 0xcbf2_9ce4_8422_2325u64;
    let under = |f: &str| if g.code_dir.is_empty() { f.to_string() } else { format!("{}/{f}", g.code_dir) };
    for f in std::iter::once("eboot.bin".to_string()).chain(dsconfig::game::MODULES.iter().map(|m| format!("sce_module/{m}"))) {
        let Ok(b) = g.source.read(&under(&f)) else {
            println!("problem = The game's {f} could not be read.");
            return 1;
        };
        for c in b.chunks(8) {
            let mut w = [0u8; 8];
            w[..c.len()].copy_from_slice(c);
            h = (h ^ u64::from_le_bytes(w)).wrapping_mul(0x100_0000_01b3).rotate_left(23);
        }
    }
    println!("code = {h:016x}");
    0
}

#[cfg(target_os = "macos")]
mod sys {
    use std::collections::HashMap;

    /// `struct rusage_info_v6` (sys/resource.h) as far as it is read here: 8 bytes each after the 16 of the uuid.
    #[repr(C)]
    struct Rusage {
        uuid: [u8; 16],
        v: [u64; 64],
    }
    /// `struct proc_threadinfo` (sys/proc_info.h).
    #[repr(C)]
    struct ThreadInfo {
        user_ns: u64,
        system_ns: u64,
        ints: [i32; 8],
        name: [u8; 64],
    }
    unsafe extern "C" {
        fn proc_pid_rusage(pid: i32, flavor: i32, out: *mut Rusage) -> i32;
        fn proc_pidinfo(pid: i32, flavor: i32, arg: u64, out: *mut core::ffi::c_void, n: i32) -> i32;
        fn sysctlbyname(name: *const i8, out: *mut core::ffi::c_void, n: *mut usize, new: *mut core::ffi::c_void, nn: usize) -> i32;
        fn mach_timebase_info(out: *mut [u32; 2]) -> i32;
        fn notify_register_check(name: *const i8, token: *mut i32) -> u32;
        fn notify_get_state(token: i32, state: *mut u64) -> u32;
    }

    fn pid() -> i32 {
        std::process::id() as i32
    }

    /// The processor's time (ns), its energy (nJ) and the memory footprint of this process so far.
    pub fn usage() -> (u64, u64, u64) {
        let mut r = Rusage { uuid: [0; 16], v: [0; 64] };
        let mut tb = [1u32, 1];
        // SAFETY: flavour 6 writes less than the space given.
        if unsafe { proc_pid_rusage(pid(), 6, &mut r) } != 0 {
            return (0, 0, 0);
        }
        unsafe { mach_timebase_info(&mut tb) };
        // (In rusage_info_v6: 0 user, 1 system, 7 phys_footprint, 40 energy_nj.)
        ((r.v[0] + r.v[1]) * tb[0] as u64 / tb[1].max(1) as u64, r.v[ENERGY], r.v[7])
    }
    const ENERGY: usize = 40;

    /// The threads' names and times (ns).
    pub fn threads() -> HashMap<u64, (String, u64)> {
        let mut ids = vec![0u64; 1024];
        // SAFETY: the sizes are those of the buffers. (PROC_PIDLISTTHREADS 6, PROC_PIDTHREADINFO 5.)
        let n = unsafe { proc_pidinfo(pid(), 6, 0, ids.as_mut_ptr().cast(), (ids.len() * 8) as i32) };
        ids.truncate((n.max(0) as usize) / 8);
        let mut m = HashMap::new();
        for id in ids {
            let mut t = ThreadInfo { user_ns: 0, system_ns: 0, ints: [0; 8], name: [0; 64] };
            let size = std::mem::size_of::<ThreadInfo>() as i32;
            if unsafe { proc_pidinfo(pid(), 5, id, (&mut t as *mut ThreadInfo).cast(), size) } == size {
                let end = t.name.iter().position(|b| *b == 0).unwrap_or(64);
                let name = String::from_utf8_lossy(&t.name[..end]).trim().to_string();
                m.insert(id, (if name.is_empty() { "(no name)".into() } else { name }, t.user_ns + t.system_ns));
            }
        }
        m
    }

    fn sysctl<T: Copy + Default>(name: &core::ffi::CStr) -> T {
        let mut v = T::default();
        let mut n = std::mem::size_of::<T>();
        unsafe { sysctlbyname(name.as_ptr().cast(), (&mut v as *mut T).cast(), &mut n, std::ptr::null_mut(), 0) };
        v
    }

    /// The Mac's swap in use, in bytes (`struct xsw_usage`: total, avail, used).
    pub fn swap_used() -> u64 {
        sysctl::<[u64; 4]>(c"vm.swapusage")[2]
    }

    /// How much of its memory the Mac has left to give, in per cent.
    pub fn memory_left() -> u32 {
        sysctl::<u32>(c"kern.memorystatus_level")
    }

    /// Memory pressure: 1 normal, 2 warning, 4 critical.
    pub fn pressure() -> u32 {
        sysctl::<u32>(c"kern.memorystatus_vm_pressure_level")
    }

    /// Thermal pressure: 0 nominal, 1 moderate, 2 heavy, 3 trapping, 4 sleeping.
    pub fn thermal() -> u64 {
        let (mut token, mut state) = (0i32, 0u64);
        // SAFETY: plain out parameters.
        unsafe {
            if notify_register_check(c"com.apple.system.thermalpressurelevel".as_ptr().cast(), &mut token) == 0 {
                notify_get_state(token, &mut state);
            }
        }
        state
    }
}

#[cfg(not(target_os = "macos"))]
mod sys {
    pub fn memory_left() -> u32 {
        0
    }
    pub fn usage() -> (u64, u64, u64) {
        (0, 0, 0)
    }
    pub fn threads() -> std::collections::HashMap<u64, (String, u64)> {
        Default::default()
    }
    pub fn swap_used() -> u64 {
        0
    }
    pub fn pressure() -> u32 {
        0
    }
    pub fn thermal() -> u64 {
        0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frame_times_and_lows() {
        // 99 frames of 10 ms and one of 110 ms.
        let mut f = vec![0u64];
        for i in 0..100 {
            f.push(f[i] + if i == 50 { 110_000 } else { 10_000 });
        }
        let v = times(&f);
        assert_eq!((v.len(), at(&v, 0.5), v[99]), (100, 10.0, 110.0));
        assert!((low(&v, 0.01) - 1000.0 / 110.0).abs() < 1e-9);
        assert_eq!((times(&[]).len(), at(&[], 0.5), low(&[], 0.01)), (0, 0.0, 0.0));
    }

    #[test]
    fn the_script_measures_every_place() {
        let s = script();
        for i in 0..PLACES.len() {
            assert!(s.contains(&format!("playerbench begin {i}\"")) && s.contains(&format!("playerbench end {i}\"")));
        }
        assert!(s.trim_end().ends_with("playerbench done\""));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn the_process_counters_move() {
        let a = sys::usage();
        let mut x = 0u64;
        for i in 0..50_000_000u64 {
            x = std::hint::black_box(x ^ i);
        }
        let b = sys::usage();
        assert!(b.0 > a.0 + 1_000_000, "{a:?} {b:?}");
        assert!(b.2 > 1 << 20 && b.2 < 1 << 36, "{b:?}");
        assert!(b.1 >= a.1 && b.1 - a.1 < 100_000_000_000, "{a:?} {b:?}");
        assert!(!sys::threads().is_empty());
    }
}
