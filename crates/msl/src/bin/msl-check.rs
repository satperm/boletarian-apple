//! `msl-check <spv dir> [--threads N] [--only cs|ps|ngg] [--every K] [--keep <dir>] [--fast] [--rect]`:
//! every module `native-compile --write` kept (`<hash>-<kind>.spv`) translated to MSL and compiled
//! by the system's Metal compiler, as the Metal back end will (docs/macos/METAL.md, F2b's gate).
//! Prints the counts by kind and the failures grouped by their first message line; `--keep` writes
//! each failing module's MSL and message there.

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Mutex;

/// The first line of a message with its numbers and identifiers in quotes blanked, as a group key.
fn group(msg: &str) -> String {
    let line = msg.lines().find(|l| l.contains("error")).or_else(|| msg.lines().next()).unwrap_or("");
    let line = line.split_once("error: ").map_or(line, |x| x.1);
    let mut out = String::new();
    let mut quoted = false;
    let mut last_digit = false;
    for ch in line.chars() {
        if ch == '\'' {
            quoted = !quoted;
            out.push(ch);
            if quoted {
                out.push('…');
            }
            continue;
        }
        if quoted {
            continue;
        }
        if ch.is_ascii_digit() {
            if !last_digit {
                out.push('#');
            }
            last_digit = true;
            continue;
        }
        last_digit = false;
        out.push(ch);
    }
    out.chars().take(160).collect()
}

#[cfg(target_os = "macos")]
fn main() {
    let mut args = std::env::args().skip(1);
    let (mut dir, mut threads, mut only, mut every, mut keep, mut fast) = (None, 8usize, None::<String>, 1usize, None::<std::path::PathBuf>, false);
    // (`--rect`: vertex stages in their rect-list form, `msl::RECT`.)
    let mut rect = false;
    while let Some(a) = args.next() {
        match a.as_str() {
            "--threads" => threads = args.next().and_then(|v| v.parse().ok()).unwrap_or(8).max(1),
            "--only" => only = args.next(),
            "--every" => every = args.next().and_then(|v| v.parse().ok()).unwrap_or(1).max(1),
            "--keep" => keep = args.next().map(std::path::PathBuf::from),
            "--fast" => fast = true,
            "--rect" => rect = true,
            "--dump" => {
                args.next();
            }
            _ => dir = Some(std::path::PathBuf::from(a)),
        }
    }
    // (`--dump <file.spv>`: that module's MSL printed, with `--rect` in its rect-list form.)
    if let Some(f) = std::env::args().skip_while(|a| a != "--dump").nth(1) {
        let bytes = std::fs::read(&f).expect("module");
        let words: Vec<u32> = bytes.chunks_exact(4).map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect();
        match msl::to_msl(&words, msl::V4 | if rect { msl::RECT } else { 0 }) {
            Ok(s) => print!("{s}"),
            Err(e) => eprintln!("{e}"),
        }
        return;
    }
    let Some(dir) = dir else {
        eprintln!("usage: msl-check <spv dir> [--threads N] [--only cs|ps|ngg] [--every K] [--keep <dir>] [--fast]");
        std::process::exit(2);
    };
    let mut files: Vec<std::path::PathBuf> = std::fs::read_dir(&dir)
        .expect("spv dir")
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().is_some_and(|x| x == "spv"))
        .filter(|p| only.as_ref().is_none_or(|k| p.file_stem().and_then(|s| s.to_str()).is_some_and(|s| s.ends_with(&format!("-{k}")))))
        .collect();
    files.sort();
    let files: Vec<_> = files.into_iter().step_by(every).collect();
    if let Some(k) = &keep {
        let _ = std::fs::create_dir_all(k);
    }
    let next = AtomicUsize::new(0);
    // (kind, stage) -> (ok, msl failures, metal failures); group -> (count, an example).
    let tally: Mutex<BTreeMap<String, [u32; 3]>> = Mutex::new(BTreeMap::new());
    let groups: Mutex<BTreeMap<(u8, String), (u32, String)>> = Mutex::new(BTreeMap::new());
    let times: Mutex<(f64, f64)> = Mutex::new((0.0, 0.0));
    let t0 = std::time::Instant::now();
    std::thread::scope(|s| {
        for _ in 0..threads {
            s.spawn(|| loop {
                let i = next.fetch_add(1, Ordering::Relaxed);
                let Some(p) = files.get(i) else { break };
                let stem = p.file_stem().and_then(|s| s.to_str()).unwrap_or("").to_string();
                let kind = stem.rsplit('-').next().unwrap_or("?").to_string();
                let bytes = std::fs::read(p).unwrap_or_default();
                let words: Vec<u32> = bytes.chunks_exact(4).map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect();
                let ta = std::time::Instant::now();
                let r = msl::to_msl(&words, msl::V4 | if rect && kind == "ngg" { msl::RECT } else { 0 });
                let tb = std::time::Instant::now();
                let (slot, msg, src) = match r {
                    Err(e) => (1, e, None),
                    Ok(src) => match msl::metal_compile(&src, true, fast) {
                        Ok(()) => (0, String::new(), None),
                        Err(e) => (2, e, Some(src)),
                    },
                };
                {
                    let mut t = times.lock().unwrap();
                    t.0 += (tb - ta).as_secs_f64();
                    t.1 += tb.elapsed().as_secs_f64();
                }
                tally.lock().unwrap().entry(kind).or_default()[slot] += 1;
                if slot != 0 {
                    let g = group(&msg);
                    let mut gs = groups.lock().unwrap();
                    let e = gs.entry((slot as u8, g)).or_insert((0, stem.clone()));
                    e.0 += 1;
                    if let Some(k) = &keep {
                        let _ = std::fs::write(k.join(format!("{stem}.txt")), &msg);
                        if let Some(src) = src {
                            let _ = std::fs::write(k.join(format!("{stem}.metal")), src);
                        }
                    }
                }
                let n = i + 1;
                if n % 500 == 0 {
                    eprintln!("  {n}/{} ({:.0} s)", files.len(), t0.elapsed().as_secs_f64());
                }
            });
        }
    });
    let t = tally.into_inner().unwrap();
    let (tm, tc) = times.into_inner().unwrap();
    let total: u32 = t.values().map(|v| v.iter().sum::<u32>()).sum();
    let ok: u32 = t.values().map(|v| v[0]).sum();
    println!("msl-check: {total} modules, {ok} compiled, {} MSL failures, {} Metal failures ({:.0} s on {threads} threads; SPIRV-Cross {:.1} s, Metal {:.1} s in all)", t.values().map(|v| v[1]).sum::<u32>(), t.values().map(|v| v[2]).sum::<u32>(), t0.elapsed().as_secs_f64(), tm, tc);
    for (k, v) in &t {
        println!("  {k}: {} ok, {} MSL failures, {} Metal failures", v[0], v[1], v[2]);
    }
    let mut gs: Vec<_> = groups.into_inner().unwrap().into_iter().collect();
    gs.sort_by(|a, b| b.1 .0.cmp(&a.1 .0));
    for ((slot, g), (n, ex)) in gs {
        println!("  {n:6}x {} {g}  (e.g. {ex})", if slot == 1 { "MSL  " } else { "Metal" });
    }
}

#[cfg(not(target_os = "macos"))]
fn main() {
    eprintln!("msl-check: macOS only (it compiles with the system's Metal compiler)");
}
