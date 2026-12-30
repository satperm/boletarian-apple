// SPDX-License-Identifier: GPL-2.0-or-later
// Tests of the launcher's model (scripts/macos/build_launcher.sh --test): one PASS line, or FAIL lines and exit 1.
import Foundation

var failures = 0
func check(_ condition: @autoclosure () -> Bool, _ what: String, line: Int = #line) {
    if !condition() { failures += 1; print("FAIL (launcher-mac/Tests/main.swift:\(line)): \(what)") }
}
let fm = FileManager.default
let tmp = fm.temporaryDirectory.appendingPathComponent("launcher-tests-\(getpid())")
defer { try? fm.removeItem(at: tmp) }
func write(_ text: String, _ path: String) {
    let u = tmp.appendingPathComponent(path)
    try! fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! text.write(to: u, atomically: true, encoding: .utf8)
}
func read(_ u: URL) -> String? { try? String(contentsOf: u, encoding: .utf8) }

// Settings: the file and back, unknown lines kept, the game's environment.
do {
    var s = LaunchSettings()
    check(LaunchSettings(text: s.text) == s, "defaults round trip")
    check(LaunchSettings(text: "") == s, "no file: defaults")
    s.gameDir = URL(fileURLWithPath: "/Games/Demon's Souls = 1/app0")
    s.scale = 85; s.picture = .metalfx; s.frameInterpolation = true; s.cap = .thirty; s.metalHUD = true; s.vibration = false; s.showLauncher = false
    s.others = ["DS_NATIVE_X=3", "future = 5", "# a note"]
    check(LaunchSettings(text: s.text) == s, "round trip: \(s.text)")
    let e = s.environment
    check(e["DS_MFX"] == "1" && e["DS_UPSCALE_OUT"] == "1920x1080" && e["DS_FRAMEGEN"] == "1" && e["DS_FRAME_CAP"] == "30", "MetalFX environment: \(e)")
    check(e["DS_NATIVE_X"] == "3" && e["future"] == nil, "only the game's own lines are passed")
    check(e["DS_RUMBLE"] == "0" && e["MTL_HUD_ENABLED"] == "1", "vibration off, HUD on")
    let d = LaunchSettings().environment
    check(d["DS_RENDER_SIZE"] == "1920x1080" && d["DS_UPSCALER"] == "off" && d["DS_FRAME_CAP"] == nil && d["DS_FRAMEGEN"] == nil && d["DS_HDR"] == nil, "defaults: native")
    check(LaunchSettings(text: "HDR=1\n").environment["DS_HDR"] == nil, "an old file's HDR=1 does nothing (0.1.8)")
    check(!s.summary.joined().contains("/Games"), "the summary names no folder")
    let l = Layout(bundle: URL(fileURLWithPath: "/A/B.app"), env: ["BOLETARIAN_DATA": tmp.path])
    let b = LaunchSettings.base(layout: l, home: l.data, game: URL(fileURLWithPath: "/g"))
    check(b["DSPORT_HOME"] == tmp.path && b["DS_LIFTED"] == tmp.path + "/native/liblifted.dylib" && b["DS_GAME"] == "/g", "base environment")
}

// The game check's lines.
do {
    let ok = GameCheck(output: "app = /g/a b/app0\nid = PPSA01341\nversion = 01.007.000\nregion = Europe\ncode = 0123456789abcdef\n")
    check(ok.problem == nil && ok.app?.path == "/g/a b/app0" && ok.code == "0123456789abcdef" && ok.line == "PPSA01341 (Europe), version 01.007.000", "a good game: \(ok)")
    check(GameCheck(output: "problem = There is no eboot.bin.\n").problem == "There is no eboot.bin.", "a problem")
    check(GameCheck(output: "").problem != nil, "nothing said is a problem")
}

// The build's lines, the pace, the key.
do {
    var s = Step(kind: .code, fraction: nil, started: Date(), detail: "")
    check(NativeBuild.read(line: "step lift", into: &s) == nil && s.fraction == 0.01, "lift")
    _ = NativeBuild.read(line: "step compile", into: &s)
    _ = NativeBuild.read(line: "progress 500/1000", into: &s)
    check(abs((s.fraction ?? 0) - 0.51) < 1e-9, "half compiled: \(s.fraction ?? -1)")
    _ = NativeBuild.read(line: "progress 5/0", into: &s)
    check(NativeBuild.read(line: "FAILED: only 3 GB free", into: &s) == "only 3 GB free", "failure")
    let t = Date()
    let p = Step(kind: .shaders, fraction: 0.25, started: t.addingTimeInterval(-60), detail: "x")
    check(p.minutesLeft(now: t) == 3 && p.line(now: t) == "25%, about 3 min left", "pace: \(p.line(now: t))")
    check(Step(kind: .code, fraction: nil, started: t, detail: "reading").line(now: t) == "reading", "no share yet: the detail")
    check(Step(kind: .code, fraction: 0.5, started: t, detail: "").minutesLeft(now: t.addingTimeInterval(3)) == nil, "too early to say")

    let l = Layout(bundle: tmp.appendingPathComponent("X.app"), env: ["BOLETARIAN_DATA": tmp.appendingPathComponent("d").path])
    check(!NativeBuild.ready(l, code: "c"), "nothing there")
    write("k1\n", "X.app/Contents/Resources/native/version.txt")
    write(NativeBuild.key(kitVersion: "k1\n", code: "c"), "d/native/built-from.txt")
    check(!NativeBuild.ready(l, code: "c"), "no library")
    write("lib", "d/native/liblifted.dylib")
    check(NativeBuild.ready(l, code: "c"), "ready")
    check(!NativeBuild.ready(l, code: "other"), "another game's code")
    write("k2\n", "X.app/Contents/Resources/native/version.txt")
    check(!NativeBuild.ready(l, code: "c"), "a newer app's kit")
}

// The shaders' marker, progress and stores.
do {
    let f = "device = Apple M3 Max (vkmtl, Metal 4)\ndriver = 4096\ntranslation = native-1\npairs = 1\n"
    check(Shaders.ready(prepared: "# x\ndate = 1\nprograms = 5 files\n" + f, fingerprint: f), "prepared")
    check(!Shaders.ready(prepared: f, fingerprint: f.replacingOccurrences(of: "4096", with: "4097")), "another driver")
    check(!Shaders.ready(prepared: f.replacingOccurrences(of: "pairs = 1\n", with: ""), fingerprint: f), "prepared by 0.1.0, without the pipelines")
    let was = f.replacingOccurrences(of: "pairs = 1", with: "pairs = 1.0a"), now = f.replacingOccurrences(of: "pairs = 1", with: "pairs = 1.0b")
    check(!Shaders.ready(prepared: was, fingerprint: now) && Shaders.onlyNames(prepared: was, fingerprint: now), "an update that forgot the names")
    check(Shaders.onlyNames(prepared: f, fingerprint: now), "the same after a version without the names' form")
    check(!Shaders.onlyNames(prepared: now, fingerprint: now) && !Shaders.onlyNames(prepared: "", fingerprint: now), "nothing or everything prepared")
    check(!Shaders.onlyNames(prepared: was, fingerprint: now.replacingOccurrences(of: "pairs = 1.", with: "pairs = 2.")), "another preparation")
    check(!Shaders.onlyNames(prepared: was, fingerprint: now.replacingOccurrences(of: "4096", with: "4097")), "another driver, all of it")
    check(!Shaders.ready(prepared: "", fingerprint: "") && !Shaders.ready(prepared: f, fingerprint: ""), "nothing known is not ready")
    check(Shaders.fraction("250 1000\n250 1000\n") == 0.25 && Shaders.fraction("x") == nil && Shaders.fraction("5 0") == nil, "progress")
    let s = tmp.appendingPathComponent("shaders")
    write("old", "shaders/vkmtl/archive/a"); write("new", "shaders/vkmtl/archive.new/a"); write("lib", "shaders/vkmtl/metallib/b")
    try! Shaders.takeNewStores(s)
    check(read(s.appendingPathComponent("vkmtl/archive/a")) == "new", "the new store in place")
    check(read(s.appendingPathComponent("vkmtl/metallib/b")) == "lib", "a store without a new one stays")
    check(!fm.fileExists(atPath: s.appendingPathComponent("vkmtl/archive.new").path) && !fm.fileExists(atPath: s.appendingPathComponent("vkmtl/archive.old").path), "nothing left over")
    write("part", "shaders/vkmtl/archive.new/s2-1.mtl4archive"); write("half", "shaders/vkmtl/archive.new/s2-2.tmp"); write("lib", "shaders/vkmtl/metallib.new/b")
    Shaders.keepUnfinished(s)
    check(read(s.appendingPathComponent("vkmtl/archive/s2-1.mtl4archive")) == "part", "a stopped preparation's pipelines are kept")
    check(read(s.appendingPathComponent("vkmtl/archive/a")) == "new" && read(s.appendingPathComponent("vkmtl/metallib/b")) == "lib", "beside those before")
    check(!fm.fileExists(atPath: s.appendingPathComponent("vkmtl/archive.new").path) && !fm.fileExists(atPath: s.appendingPathComponent("vkmtl/metallib.new").path) && !fm.fileExists(atPath: s.appendingPathComponent("vkmtl/archive/s2-2.tmp").path), "no half file")
}

// Saves: never lost.
do {
    let store = SaveStore(saves: tmp.appendingPathComponent("s/saves"), backups: tmp.appendingPathComponent("s/Save Backups"))
    check(!store.hasSaves && (try! store.backUp(label: "x")) == nil, "nothing to back up")
    check((try? store.startNewGame()) == nil, "a new game needs a backup")
    write("one", "s/saves/1/PPSA01341/SAVEDATA0PlayerProfile0/data")
    let first = try! store.backUp(label: "before/boss")!
    check(first.name.hasSuffix(" before-boss") && store.list().count == 1, "a named backup: \(first.name)")
    try! store.autoBackUp()
    check(store.list().count == 1, "unchanged saves are not backed up again")
    write("two", "s/saves/1/PPSA01341/SAVEDATA0PlayerProfile0/data")
    try! store.autoBackUp()
    check(store.list().filter(\.isAuto).count == 1 && store.list().count == 2, "changed ones are")
    for i in 0..<(SaveStore.autoKeep + 3) { write("n\(i)", "s/saves/1/PPSA01341/SAVEDATA0PlayerProfile0/data"); try! store.autoBackUp() }
    check(store.list().filter(\.isAuto).count == SaveStore.autoKeep, "only the newest automatic ones stay")
    check(store.list().contains { $0.name == first.name }, "a named backup is never taken away")
    let last = read(store.saves.appendingPathComponent("1/PPSA01341/SAVEDATA0PlayerProfile0/data"))
    try! store.restore(store.list().first { $0.name == first.name }!)
    check(read(store.saves.appendingPathComponent("1/PPSA01341/SAVEDATA0PlayerProfile0/data")) == "one", "restored")
    check(store.list().contains { $0.name.hasSuffix("before restore") && read($0.url.appendingPathComponent("saves/1/PPSA01341/SAVEDATA0PlayerProfile0/data")) == last }, "the saves before it are kept")
    write("win", "win/Regaliant/saves/1/PPSA01342/SAVEDATA0PlayerProfile0/data"); write("bak", "win/Regaliant/logs/SAVEDATA0x/data")
    try! store.importSaves(from: tmp.appendingPathComponent("win"))
    check(read(store.saves.appendingPathComponent("1/PPSA01341/SAVEDATA0PlayerProfile0/data")) == "win", "imported")
    check(store.list().contains { $0.name.hasSuffix("before import") }, "backed up before the import")
    write("x", "empty/readme.txt")
    check((try? store.importSaves(from: tmp.appendingPathComponent("empty"))) == nil && store.hasSaves, "a folder without saves changes nothing")
    try! store.startNewGame()
    check(!store.hasSaves && store.list().contains { $0.name.hasSuffix("before new game") }, "a new game leaves a backup")
    check(!(try! fm.contentsOfDirectory(atPath: store.backups.path)).contains { $0.hasPrefix(".") }, "no half copies")
}

// Controls: the defaults, the file and back, one input one target.
do {
    var c = Controls()
    let cross = Controls.targets.first { $0.key == "cross" }!, r1 = Controls.targets.first { $0.key == "r1" }!
    check(c.isDefault && c[cross] == ["E", "Enter"] && Controls(text: c.text) == c, "defaults: \(c[cross])")
    for (i, t) in Controls.defaults { check(Controls.canonical(i) == i && Controls.targets.contains { $0.key == t }, "default \(i) = \(t)") }
    c.bind("E", to: r1)
    check(c[cross] == ["Enter"] && c[r1].contains("E"), "an input has one target")
    c.bind("Shift+Mouse4", to: cross, replacing: "Enter")
    check(c[cross] == ["Shift+Mouse4"] && !c.isDefault, "replaced in its place")
    c.unbind("Shift+Mouse4")
    check(c[cross].isEmpty, "cleared")
    let file = "# mine\nmouse_look = 1\nmouse_sensitivity = 2.5\n\nw = ls_up   # go\nshift + mouse1 = r2\nPadA = cross\nBanana = cross\n"
    let k = Controls(text: file)
    check(k[Controls.targets.first { $0.key == "ls_up" }!] == ["W"] && k[Controls.targets.first { $0.key == "r2" }!] == ["Shift+Mouse1"], "case and spaces")
    check(k.text.contains("mouse_sensitivity = 2.5") && k.text.contains("# mine") && k.text.contains("PadA = cross") && k.text.contains("# go"), "the rest of the file stays: \(k.text)")
    check(Controls(text: k.text).text == k.text, "stable")
    check(Controls(text: "nothing here").isDefault, "a file without bindings: the defaults")
    for n in Set(Controls.keyCodes.values) { check(Controls.canonical(n) == n, "key \(n)") }
    check(Controls.label("Shift+WheelUp") == "⇧ Wheel ↑" && Controls.label("Q") == "Q", "labels")
}

// The Mac: power, held memory, macOS's own work, the hint chosen.
do {
    let high = PowerState.parse(settings: " powermode            2\n sleep 1", source: "Now drawing from 'AC Power'")
    check(high == PowerState(mode: .high, onAC: true) && high?.line == "power adapter, High Power", "high power")
    check(PowerState.parse(settings: " lowpowermode         1", source: "Now drawing from 'Battery Power'") == PowerState(mode: .lowPowerOnly(on: true), onAC: false), "low power only")
    check(PowerState.parse(settings: "", source: "") == nil, "unknown")
    check(Hint.heldMB(ioclasscount: "IOGPUSubMemoryDescriptor = 81920\n") == 5120 && Hint.heldMB(ioclasscount: "") == 0, "held memory")
    check(Hint.housekeeping(ps: " 45.5 mds_stores\n 30.0 mdworker_shared\n 90.0 dsport\n  2.0 XProtectRemedia\n") == 77, "macOS's work")
    check(SystemInfo.gpuCores(ioreg: "  | \"gpu-core-count\" = 30\n") == 30 && SystemInfo.gpuCores(ioreg: "") == nil, "GPU cores")
    func h(_ m: Int = 36, held: Int = 0, work: Int = 0, _ p: PowerState? = high, free: Int? = 100, room: Bool = false) -> String? {
        Hint.choose(memoryGB: m, heldMB: held, housekeeping: work, power: p, freeGB: free, needsRoom: room)?.text
    }
    check(h() == nil, "nothing to say")
    check(h(free: 5, room: true)?.contains("5 GB") == true && h(free: 5) == nil, "room on the disk, when it is needed")
    check(h(held: 6000)?.contains("Restart") == true && h(work: 80)?.contains("busy") == true && h(16)?.contains("16 GB") == true, "held, busy, small")
    check(h(36, PowerState(mode: .low, onAC: true))?.contains("Low Power Mode") == true && h(36, PowerState(mode: .automatic, onAC: true))?.contains("High Power") == true, "power")
}

// A problem without a crash: the issue, and the zip without the player's name.
do {
    let me = NSUserName()
    let layout = Layout(bundle: tmp, env: ["BOLETARIAN_DATA": tmp.appendingPathComponent("rep").path])
    write("[1.0][a] I: mount /Users/\(me)/Games/app0\n[2.0][b] W: something odd\n", "rep/logs/20270101-101010/dsport.log")
    write("x", "rep/benchmark/logs/20270102-101010/dsport.log")
    write("x", "rep/logs/launcher/build.log")
    write("GAME=/Users/\(me)/Games\n", "rep/launcher.conf")
    check(layout.sessions().map(\.lastPathComponent) == ["20270102-101010", "20270101-101010"], "the last sessions: \(layout.sessions())")
    var r = ProblemReport(system: .current(appVersion: "0.1.0"), settings: ["native"])
    r.text = "Flickering tiles + black sky"; r.place = "1-1"; r.session = "20270101-101010"
    r.log = "[2.0][b] W: at /Users/\(me)/x\n"
    let u = r.issue(attachment: "p.zip").absoluteString
    check(u.contains("Flickering") && u.contains("%2B") && !u.contains("+") && u.contains("p.zip") && !u.contains(me) && u.count < 7500, "the problem's issue: \(u)")
    r.text = String(repeating: "Очень долгий рассказ. ", count: 400)
    check(r.issue(attachment: "p.zip").absoluteString.count <= 7500, "a long story still fits: \(r.issue(attachment: "p.zip").absoluteString.count)")
    let zip = try? ReportBundle.write(name: "p", texts: ["report.md": r.body(attachment: nil)], copies: [layout.logs.appendingPathComponent("20270101-101010/dsport.log"), layout.settings], layout: layout)
    let out = tmp.appendingPathComponent("rep/out")
    check(zip != nil && Shell.run(["/usr/bin/ditto", "-x", "-k", zip!.path, out.path]).status == 0, "the zip")
    let log = (try? String(contentsOf: out.appendingPathComponent("p/dsport.log"), encoding: .utf8)) ?? "", conf = (try? String(contentsOf: out.appendingPathComponent("p/launcher.conf"), encoding: .utf8)) ?? ""
    check(log.contains("mount ~/Games/app0") && conf == "GAME=~/Games\n" && !log.contains(me), "no names in the zip: \(log)\(conf)")
}

// MetalFX's drawn size.
do {
    var s = LaunchSettings(text: "PICTURE=metalfx\nMETALFX_SCALE=83\n")
    check(s.scale == 85 && s.environment["DS_RENDER_SIZE"] == "1632x918" && s.environment["DS_UPSCALE_OUT"] == "1920x1080", "85 %: \(s.environment)")
    for p in stride(from: 50, through: 100, by: 5) {
        s.scale = p
        check(s.drawn.width * 100 == 1920 * p && s.drawn.height * 100 == 1080 * p && s.drawn.width % 2 == 0 && s.drawn.height % 2 == 0, "\(p) %")
    }
    check(LaunchSettings(text: "METALFX_SCALE=7").scale == 50 && LaunchSettings(text: "METALFX_SCALE=x").scale == 70 && LaunchSettings(text: "METALFX_SCALE=900").scale == 100, "limits")
    s.picture = .native
    check(s.environment["DS_RENDER_SIZE"] == "1920x1080" && s.environment["DS_MFX"] == nil, "native keeps its size")
}

// Updates: versions, the choice of a release, the checks of a download.
do {
    let v = { AppVersion($0)! }
    check(v("v0.1.0") == v("0.1") && v("0.1.0") < v("0.1.1") && v("0.9.0") < v("0.10.0") && v("1.0.0-beta.2") < v("1.0.0") && v("1.0.0-beta.2") < v("1.0.0-beta.10"), "order of versions")
    check(AppVersion("dev-6c71dd4") == nil && AppVersion("") == nil && AppVersion("1") == nil && AppVersion("0.x") == nil, "no versions")
    let sum = String(repeating: "ab", count: 32)
    func rel(_ tag: String, draft: Bool = false, name: String = "Boletarian-Apple-x.zip", digest: String?) -> String {
        "{\"tag_name\": \"\(tag)\", \"draft\": \(draft), \"prerelease\": true, \"body\": \"Notes\", \"html_url\": \"https://github.com/x\", \"assets\": [{\"name\": \"\(name)\", \"size\": 5, \"digest\": \(digest.map { "\"\($0)\"" } ?? "null"), \"browser_download_url\": \"https://github.com/x.zip\"}]}"
    }
    let list = "[" + [rel("v0.1.0", digest: "sha256:" + sum), rel("v0.3.0", draft: true, digest: "sha256:" + sum), rel("v0.4.0", digest: nil),
                      rel("v0.5.0", name: "Source.zip", digest: "sha256:" + sum), rel("v0.2.0", digest: "sha256:" + sum), rel("nightly", digest: "sha256:" + sum)].joined(separator: ",") + "]"
    let u = AppUpdate.newest(in: Data(list.utf8), after: v("0.1.0"))
    check(u?.version == v("0.2.0") && u?.sha256 == sum && u?.size == 5, "the newest whole release: \(String(describing: u))")
    check(AppUpdate.newest(in: Data(list.utf8), after: v("0.2.0")) == nil && AppUpdate.newest(in: Data("{}".utf8), after: v("0.1.0")) == nil, "nothing newer, or no list")
    let now = Date()
    check(Updater.due(last: nil) && Updater.due(last: now.addingTimeInterval(-90000), now: now) && !Updater.due(last: now.addingTimeInterval(-3600), now: now), "once a day")
    write("not a zip", "up/app.zip")
    let zip = tmp.appendingPathComponent("up/app.zip")
    check((try? Updater.sha256(of: zip)) == "a3989126344744ef800dbc88bf7e744853f3f2eac75c9ab3301f4e845ef22078", "SHA-256")
    if let u { check((try? Updater.unpack(zip, update: u, into: tmp.appendingPathComponent("up"))) == nil, "a wrong checksum is refused") }
    check(Updater.obstacle(bundle: URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/y/d/A.app")) != nil && Updater.obstacle(bundle: URL(fileURLWithPath: "/System/Applications/Chess.app")) != nil, "places that cannot be written to")
}

// The benchmark: the game's file, the limits, the report, the link.
do {
    let json = """
    {"version": 1, "places": 4, "swap_before_mb": 0, "swap_after_mb": 1024, "thermal_before": 0, "thermal_after": 0, "pressure": 1, "scenes": [
     {"place": "Boletaria 1-1, the start", "seconds": 20.0, "frames": 1200, "fps": 59.90, "low1": 50.0, "low01": 40.0, "p50": 16.60, "p95": 18.00, "p99": 20.00, "max": 25.0, "over33": 0, "over50": 0, "gpu_ms": 15.00, "gpu_busy": 88, "cpu_cores": 4.1, "cpu_watts": 9.5, "footprint_mb": 20480, "threads": [{"name": "native-exec", "percent": 88}]},
     {"place": "Boletaria 1-2, Tower Knight's bridge", "seconds": 20.0, "frames": 900, "fps": 45.00, "low1": 38.0, "low01": 30.0, "p50": 22.00, "p95": 25.00, "p99": 27.00, "max": 40.0, "over33": 2, "over50": 0, "gpu_ms": 21.50, "gpu_busy": 97, "cpu_cores": 4.0, "cpu_watts": 9.0, "footprint_mb": 21504, "threads": [{"name": "native-exec", "percent": 71}, {"name": "job 3", "percent": 40}]}]}
    """
    let run = BenchmarkRun.read(Data(json.utf8))
    check(run != nil && BenchmarkRun.read(Data("{}".utf8)) == nil, "the game's file")
    if let run {
        let sys = SystemInfo(appVersion: "0.1.0", model: "Mac15,8", chip: "Apple M3 Max", cpuCores: 14, gpuCores: 30, memoryGB: 36, macOS: "Version 27.3 (Build X)")
        let r = BenchmarkReport(run: run, system: sys, display: "3456x2234 at 120 Hz", power: PowerState(mode: .high, onAC: true), settings: ["native 1920x1080", "full screen"], cap: 60)
        check(r.limits == [.cap, .gpu], "limits: \(r.limits)")
        check(abs(run.fps - 51.39) < 0.01 && run.low1 == 38 && run.peakMB == 21504, "over all places: \(run.fps)")
        check(r.verdict.hasPrefix("The graphics chip"), r.verdict)
        check(r.notes.contains { $0.contains("swap grew by 1.0 GB") } && r.notes.contains("Only 2 of 4 places were measured"), "notes: \(r.notes)")
        let rows = r.table.split(separator: "\n")
        check(rows.count == 3 && rows[1].contains("59.9") && rows[1].hasSuffix("cap") && rows[2].hasSuffix("GPU"), "table:\n\(r.table)")
        check(r.text.contains("Apple M3 Max (14 CPU, 30 GPU cores), 36 GB, Mac15,8, macOS 27.3") && r.text.contains("native-exec 71, job 3 40"), r.text)
        let back = try? JSONSerialization.jsonObject(with: Data(r.json.utf8)) as? [String: Any]
        check(back?["chip"] as? String == "Apple M3 Max" && (back?["limits"] as? [String])?.count == 2, "JSON")
        let u = r.issueURL?.absoluteString ?? ""
        check(u.hasPrefix("https://github.com/satperm/boletarian-apple/issues/new?title=Benchmark") && u.count < 7500, "issue link: \(u.count)")
    }
    var cpu = run!.scenes[1]; cpu.gpu_busy = 60
    check(BenchmarkReport.limit(cpu, cap: 60) == .cpu && BenchmarkReport.limit(cpu, cap: 30) == .cap, "the processor, or the cap")
    check(BenchmarkReport.progress("2 4 Boletaria 1-2, Tower Knight's bridge") == "place 2 of 4, Boletaria 1-2, Tower Knight's bridge" && BenchmarkReport.progress("") == nil, "progress")
    check(BenchmarkReport.progress("0 17 Making a hero") == "Making a hero" && BenchmarkReport.failure("failed No hero.") == "No hero." && BenchmarkReport.failure("1 17 The Nexus") == nil, "before the places, and a failure")
    if var many = BenchmarkRun.read(Data(json.utf8)), let one = many.scenes.last {
        many.scenes = (0..<17).map { i in var s = one; s.place = "Valley of Defilement 5-\(i)"; return s }
        let r = BenchmarkReport(run: many, system: .current(appVersion: "0.1.0"), display: "3456x2234 at 120 Hz", power: PowerState(mode: .high, onAC: true), settings: ["native 1920x1080", "full screen"], cap: 60)
        check((r.issueURL?.absoluteString.count ?? 0) < 7500, "issue link with every level: \(r.issueURL?.absoluteString.count ?? 0)")
    }
}

// The crash report: the cause, no names of people, a link that fits.
do {
    let sys = SystemInfo(appVersion: "0.1.0", model: "Mac15,8", chip: "Apple M3 Max", cpuCores: 14, gpuCores: 30, memoryGB: 36, macOS: "Version 27.3")
    let log = (0..<200).map { "[ \($0).0][main] I: line \($0)" }.joined(separator: "\n") + "\n[ 201.0][gpu] E: device lost at /Users/someone/x\n[ 202.0][gpu] E: device lost at /Users/someone/x\n"
    let r = CrashReport(status: 139, crash: "SIGSEGV at 0x0 in thread job 3 (/Users/someone/Games)\nmore", log: log, session: "20261226-101010", system: sys, settings: ["native 1920x1080"], minutes: 12, home: "/Users/someone")
    check(r.summary == "The game stopped: SIGSEGV at 0x0 in thread job 3 (~/Games)", r.summary)
    check(!r.report.contains("someone") && r.report.contains("Played: 12 min") && r.report.components(separatedBy: "device lost").count <= 4, "report")
    let i = r.issue()
    check(i.url.absoluteString.count <= CrashReport.maxIssueURL, "the link fits: \(i.url.absoluteString.count)")
    check(CrashReport(status: 137, crash: nil, log: "", session: nil, system: sys, settings: [], minutes: nil).summary.contains("memory"), "ended by macOS")
    check(CrashReport(status: 3, crash: nil, log: "", session: nil, system: sys, settings: [], minutes: nil).summary == "The game stopped with status 3.", "a status")
    let ips = "{\"app_name\":\"dsport\"}\n{\"procName\":\"dsport\",\"exception\":{\"type\":\"EXC_BAD_ACCESS\",\"signal\":\"SIGSEGV\",\"subtype\":\"KERN_INVALID_ADDRESS at 0x0\"}}"
    check(CrashReport.native(ips: ips, file: "a.ips") == "EXC_BAD_ACCESS (SIGSEGV), KERN_INVALID_ADDRESS at 0x0 (a.ips)", "macOS's report")
    check(CrashReport.native(ips: ips.replacingOccurrences(of: "dsport", with: "other"), file: "a.ips") == nil, "another program's")
}

// The newest session of the logs.
do {
    let l = Layout(bundle: tmp, env: ["BOLETARIAN_DATA": tmp.appendingPathComponent("n").path])
    check(l.newestSession() == nil, "no session")
    for n in ["20261225-101010", "20261226-090909", "launcher", "Reports"] { write("x", "n/logs/\(n)/dsport.log") }
    check(l.newestSession()?.lastPathComponent == "20261226-090909", "the newest session")
}

// The game's pictures: in the folder chosen, in `app0` in it, and none.
do {
    write("x", "art/inner/app0/sce_sys/pic0.png"); write("x", "art/inner/notes/readme.txt"); write("x", "art/none/readme.txt")
    let at = { (p: String) in GameArtFolder.find(tmp.appendingPathComponent(p)).path }
    check(at("art/inner").hasSuffix("art/inner/app0/sce_sys"), "the outer folder: \(at("art/inner"))")
    check(at("art/inner/app0").hasSuffix("art/inner/app0/sce_sys"), "app0 itself: \(at("art/inner/app0"))")
    check(at("art/none").hasSuffix("art/none/sce_sys"), "none: \(at("art/none"))")
}

if failures > 0 { print("\(failures) failed"); exit(1) }
print("PASS")
