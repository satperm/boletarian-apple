//! The route benchmark (`DS_BENCH=<run seconds>[:<shot every n ms>]`, development): the game
//! taken from its start to the gameplay of the save it continues, then a run straight ahead, its
//! frames timed and kept.
//!
//! - To the gameplay: X held for 7 s, let go for 1.5 s (longer than a piece of the hold), again (a press for each menu and a hold
//!   long enough to skip a cutscene), until, after a menu was open, the HUD is up with no menu
//!   open for 2 s (`uistate`); X let go then (an X in the gameplay opens the gestures). The hold is laid in
//!   pieces of a second so it ends within one.
//! - The run: after `DS_BENCH_SETTLE` seconds (default 5) standing, the left stick along the
//!   route for the run's seconds (`DS_BENCH_ROUTE`, legs of a direction and seconds, repeated:
//!   `f10,b6` by default, ahead 10 s and back 6 s (back as long, or 7 s, ran past the start into the gate behind it: turning takes time); f, b, l, r, s (standing). Straight ahead the run met a wall
//!   past the first tunnel and stood there); every flip's time taken (the flip counter polled every 2 ms), and
//!   the frames shown kept small (`burst`, native's presenter: `bench_NNNN.png` with
//!   `bench.csv` in the run's folder), at most one per `shot every` ms (default 50: 20 a second).
//! - The report: `bench.txt` in the run's folder and a log line `bench: ...` (frames, average FPS,
//!   the 1% and 0.1% lows, frame time percentiles); `DS_BENCH_QUIT=1` ends the session after it.

use std::sync::atomic::Ordering::Relaxed;
use std::time::{Duration, Instant};

struct Opts {
    run: f64,
    shot_ms: u64,
    settle: f64,
    quit: bool,
    route: Vec<((i32, i32), f64)>,
}

/// `DS_BENCH_ROUTE`: "f8,b8" -> [((0,-127), 8.0), ((0,127), 8.0)].
fn route(v: &str) -> Vec<((i32, i32), f64)> {
    v.split(',')
        .filter_map(|leg| {
            let leg = leg.trim();
            let dir = match leg.chars().next()? {
                'f' => (0, -127),
                'b' => (0, 127),
                'l' => (-127, 0),
                'r' => (127, 0),
                's' => (0, 0),
                _ => return None,
            };
            let secs = leg[1..].parse::<f64>().ok()?.clamp(0.5, 600.0);
            Some((dir, secs))
        })
        .collect()
}

fn opts() -> Option<Opts> {
    let v = std::env::var("DS_BENCH").ok()?;
    let mut it = v.split(':');
    let run = it.next()?.trim().parse::<f64>().ok()?.clamp(1.0, 3600.0);
    let shot_ms = it.next().and_then(|s| s.trim().parse::<u64>().ok()).unwrap_or(50);
    let settle = std::env::var("DS_BENCH_SETTLE").ok().and_then(|s| s.trim().parse::<f64>().ok()).unwrap_or(5.0);
    let quit = std::env::var("DS_BENCH_QUIT").ok().as_deref() == Some("1");
    let mut route = route(&std::env::var("DS_BENCH_ROUTE").unwrap_or_else(|_| "f10,b6".into()));
    if route.is_empty() {
        route = vec![((0, -127), 600.0)];
    }
    Some(Opts { run, shot_ms, settle, quit, route })
}

/// Starts the benchmark's thread when `DS_BENCH` asks for it.
pub fn start() {
    let Some(o) = opts() else { return };
    crate::info!("bench: a run of {:.0} s after the gameplay's start (a frame kept every {} ms at most)", o.run, o.shot_ms);
    let _ = std::thread::Builder::new().name("bench".into()).spawn(move || run(o));
}

fn in_game() -> bool {
    crate::uistate::hud_count().is_some_and(|n| n > 0) && crate::uistate::menu_depth() == Some(0)
}

fn flips() -> u64 {
    crate::gpu::FRAMES.load(Relaxed)
}

fn run(o: Opts) {
    let t0 = Instant::now();
    // To the gameplay.
    let mut up_since: Option<Instant> = None;
    let mut hold_start = Instant::now();
    let mut holding = false;
    // (The title's own screens before its main menu show HUD scenes with no menu too: the
    // gameplay counts only after a menu was open. Each change of the two logged.)
    let mut seen_menu = false;
    let mut state = (None, None);
    // (The log read as the self-play reads it: the main menu's movie, then the HUD's item text
    // from the text hook, `DS_TEXT_HOOK=86d2ee:r13+8*:r13+10*`, `DS_BENCH_HUD_TEXT`, default
    // "Grass": the save's item in hand.)
    crate::log::tap_on();
    let hud_text = std::env::var("DS_BENCH_HUD_TEXT").unwrap_or_else(|_| "Grass".into());
    // (Only a hook in place counts: the native process has none, the title's text in x86 patches.)
    let texts = || crate::exception::TEXT_ACTIVE.load(std::sync::atomic::Ordering::Relaxed);
    let (mut cursor, mut main_menu, mut item) = (0u64, false, false);
    loop {
        let (lines, c) = crate::log::tap_read(cursor);
        cursor = c;
        for l in &lines {
            if !main_menu && l.contains("main_menu.bk2") {
                main_menu = true;
                crate::info!("bench: the main menu at {:.0} s", t0.elapsed().as_secs_f64());
            } else if main_menu && !item && l.contains("text: ") && l.contains(hud_text.as_str()) {
                item = true;
                crate::info!("bench: the HUD's item text at {:.0} s", t0.elapsed().as_secs_f64());
            }
        }
        let now = (crate::uistate::hud_count(), crate::uistate::menu_depth());
        if now != state {
            crate::info!("bench: HUD scenes {:?}, menu depth {:?} at {:.0} s", now.0, now.1, t0.elapsed().as_secs_f64());
            state = now;
        }
        seen_menu |= now.1.is_some_and(|d| d > 0);
        if seen_menu && main_menu && (item || !texts()) && in_game() {
            let t = *up_since.get_or_insert_with(Instant::now);
            if t.elapsed() >= Duration::from_secs(2) {
                break;
            }
        } else {
            up_since = None;
        }
        let held = hold_start.elapsed();
        if holding && held >= Duration::from_secs(7) {
            holding = false;
            hold_start = Instant::now();
        } else if !holding && held >= Duration::from_millis(1500) && t0.elapsed() >= Duration::from_secs(20) {
            holding = true;
            hold_start = Instant::now();
        }
        // (While the HUD is up the hold is let go: a cutscene hides it, a menu over the game
        // shows a depth.)
        if holding && up_since.is_none() {
            let _ = crate::input::press_for("cross", Duration::from_millis(1100));
        }
        std::thread::sleep(Duration::from_millis(500));
        if t0.elapsed() > Duration::from_secs(1200) {
            crate::warn!("bench: no gameplay after 20 minutes; given up");
            return;
        }
    }
    #[cfg(target_os = "macos")]
    if ::native::gpu::ALIAS.load(Relaxed) {
        crate::info!("bench: alias: blocks, refused, heaps, resident, bound too early, committed, places reused, heaps let go, pages untouched: {:?}; written bindings outside {}", ::native::gpu::alias_stats(), ::native::record::MARKED_OWN.load(Relaxed));
    }
    crate::info!("bench: in the game at flip {} ({:.0} s after the start); standing {:.0} s", flips(), t0.elapsed().as_secs_f64(), o.settle);
    std::thread::sleep(Duration::from_secs_f64(o.settle));

    // The run.
    let run = Duration::from_secs_f64(o.run);
    let start = Instant::now();
    let mut leg = 0usize;
    let mut leg_end = Duration::ZERO;
    let f0 = flips();
    let mut times: Vec<f64> = Vec::new(); // ms from the run's start, a flip each
    let mut last = f0;
    let mut next_shot = Instant::now();
    let mut shots = 0u32;
    while start.elapsed() < run {
        if start.elapsed() >= leg_end {
            let ((x, y), secs) = o.route[leg % o.route.len()];
            let d = Duration::from_secs_f64(secs).min(run.saturating_sub(start.elapsed()));
            crate::input::hold_stick(false, x, y, d + Duration::from_millis(50));
            leg_end = start.elapsed() + d;
            leg += 1;
        }
        let f = flips();
        if f != last {
            let ms = start.elapsed().as_secs_f64() * 1000.0;
            for _ in last..f {
                times.push(ms);
            }
            last = f;
            if Instant::now() >= next_shot {
                // (`DS_BENCH_SHOT_W=<px>`: the kept frames' width, 640 by default; 1920 to judge a picture.)
                let w = std::env::var("DS_BENCH_SHOT_W").ok().and_then(|v| v.parse().ok()).unwrap_or(640);
                crate::native_rt::present::request_burst(format!("bench_{shots:04}"), 1, w);
                shots += 1;
                next_shot = Instant::now() + Duration::from_millis(o.shot_ms);
            }
        }
        std::thread::sleep(Duration::from_millis(2));
    }
    let secs = start.elapsed().as_secs_f64();
    let report = report(&times, secs, flips() - f0, shots);
    crate::info!("bench: {report}");
    if let Some(dir) = crate::run_dir() {
        let mut csv = String::from("flip_ms\n");
        for t in &times {
            csv += &format!("{t:.1}\n");
        }
        let _ = std::fs::write(dir.join("bench-flips.csv"), csv);
        let _ = std::fs::write(dir.join("bench.txt"), format!("{report}\n"));
    }
    if o.quit {
        std::thread::sleep(Duration::from_secs(2));
        crate::quit::REQUESTED.store(true, std::sync::atomic::Ordering::SeqCst);
    }
}

/// Frames, average FPS, lows and frame time percentiles of a run.
fn report(times: &[f64], secs: f64, n: u64, shots: u32) -> String {
    let mut dt: Vec<f64> = times.windows(2).map(|w| w[1] - w[0]).filter(|d| *d > 0.0).collect();
    if dt.is_empty() {
        return format!("{n} flips in {secs:.1} s: too few to time");
    }
    let avg_fps = n as f64 / secs;
    dt.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let pct = |p: f64| dt[((dt.len() as f64 - 1.0) * p).round() as usize];
    // (The lows: the average FPS over the slowest 1% and 0.1% of the frames.)
    let low = |frac: f64| {
        let k = ((dt.len() as f64 * frac).ceil() as usize).max(1);
        let s: f64 = dt[dt.len() - k..].iter().sum();
        1000.0 * k as f64 / s
    };
    format!(
        "{n} flips in {secs:.1} s: {avg_fps:.2} FPS average, 1% low {:.2}, 0.1% low {:.2}; frame ms p50 {:.1} p90 {:.1} p99 {:.1} max {:.1}; {shots} frames kept (bench_NNNN_0000.png)",
        low(0.01),
        low(0.001),
        pct(0.5),
        pct(0.9),
        pct(0.99),
        dt[dt.len() - 1]
    )
}
