// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-FileCopyrightText: Copyright 2026 satperm
// SPDX-License-Identifier: GPL-2.0-or-later
// The launcher's state: from Play to the game by way of the two things made once from the player's files, the native code and
// the shaders; the benchmark; what is said when the game stops with an error. After iss_mac_port's launcher/App/LauncherModel.swift.
import AppKit
import Foundation

@MainActor
final class LauncherModel: ObservableObject {
    enum Goal { case game, benchmark, prepare }
    enum Native: Equatable { case unknown, absent, ready, failed(String) }

    @Published var settings = LaunchSettings()
    @Published private(set) var check: GameCheck?
    @Published private(set) var checking = false
    @Published private(set) var native = Native.unknown
    /// nil: not known yet.
    @Published private(set) var shadersReady: Bool?
    /// Only the names of the shaders' libraries are missing, after an update (`Shaders.onlyNames`).
    private var onlyNames = false

    /// The code or the shaders are being made.
    @Published private(set) var step: Step?
    /// The game (or the benchmark) runs.
    @Published private(set) var running = false
    @Published private(set) var stopping = false
    @Published private(set) var benchmarking = false
    @Published private(set) var benchmarkPlace: String?
    @Published var benchmarkReport: BenchmarkReport?
    @Published private(set) var hint: Hint?
    @Published private(set) var exitMessage: String?
    @Published private(set) var crashReport: CrashReport?
    @Published private(set) var crashBundle: URL?
    @Published var showingCrashReport = false
    @Published var showingProblem = false
    @Published var showingSaves = false
    @Published var showingControls = false

    let layout: Layout
    let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    var onStarted: (() -> Void)?
    var onExit: ((Int32) -> Void)?

    private var process: Process?
    private var goal = Goal.game
    private var logURL: URL?
    private var started = Date()
    private var timer: Timer?
    private var activity: NSObjectProtocol?

    let updates: UpdateModel

    init(layout: Layout) {
        self.layout = layout
        updates = UpdateModel(current: appVersion, bundle: layout.bundle)
    }

    var busy: Bool { running || step != nil }
    var game: URL? { check?.problem == nil ? check?.app : nil }
    var gameProblem: String? {
        guard settings.gameDir != nil else { return "Choose the game folder." }
        return check?.problem
    }
    var canPlay: Bool { !busy && !checking && game != nil }
    /// The benchmark measures the native game: it waits until that has been built.
    var canBenchmark: Bool { canPlay && native == .ready }
    var canSkipWindow: Bool { !settings.showLauncher && settings.gameDir != nil }
    var saves: SaveStore { SaveStore(layout: layout) }
    /// The first start's work is still ahead.
    var firstStart: Bool { native == .absent || shadersReady == false }
    /// The native game is there, but made by an earlier version of the app.
    var rebuild: Bool { native == .absent && FileManager.default.fileExists(atPath: layout.library.path) }

    // MARK: Settings and the game folder

    func load() {
        settings = LaunchSettings(contentsOf: layout.settings)
        checkGame()
        refreshHint()
    }

    func save() { try? settings.write(to: layout.settings) }

    func chooseGameFolder() {
        let panel = NSOpenPanel()
        panel.message = "Choose the Demon's Souls folder (the one with eboot.bin and sce_sys)."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = settings.gameDir
        guard panel.runModal() == .OK, let url = panel.url else { return }
        settings.gameDir = url
        save()
        checkGame()
    }

    /// The folder, then whether the native code and the shaders are there for it.
    func checkGame(then: (@MainActor @Sendable () -> Void)? = nil) {
        guard let dir = settings.gameDir else { check = nil; native = .unknown; return }
        checking = true
        let (layout, base) = (layout, baseEnvironment(home: layout.data, game: dir))
        DispatchQueue.global(qos: .userInitiated).async {
            let c = GameRunner.check(dir, layout: layout)
            let ready = c.problem == nil && NativeBuild.ready(layout, code: c.code)
            DispatchQueue.main.async {
                self.check = c
                self.native = c.problem != nil ? .unknown : ready ? .ready : .absent
                self.checking = false
                then?()
            }
            let marker = (try? String(contentsOf: layout.shaders.appendingPathComponent("prepared.txt"), encoding: .utf8)) ?? ""
            let now = marker.isEmpty ? "" : GameRunner.fingerprint(layout: layout, environment: base)
            let (s, names) = (Shaders.ready(prepared: marker, fingerprint: now), Shaders.onlyNames(prepared: marker, fingerprint: now))
            DispatchQueue.main.async { self.shadersReady = s; self.onlyNames = names }
        }
    }

    /// The game's own icon from the player's copy, for the window and the Dock: the app carries no artwork of the game.
    var gameIcon: NSImage? {
        guard let dir = game else { return nil }
        let url = dir.appendingPathComponent("sce_sys/icon0.png")
        if url != iconURL {
            iconURL = url
            icon = NSImage(contentsOf: url).map(Self.tile)
            if let icon { NSApp.applicationIconImage = icon }
        }
        return icon
    }
    /// The square picture in the shape of macOS's icons: 824 of 1024, round corners.
    private static func tile(_ image: NSImage) -> NSImage {
        NSImage(size: NSSize(width: 512, height: 512), flipped: false) { _ in
            let r = NSRect(x: 50, y: 50, width: 412, height: 412)
            NSBezierPath(roundedRect: r, xRadius: 93, yRadius: 93).addClip()
            image.draw(in: r)
            return true
        }
    }
    private var iconURL: URL?
    private var icon: NSImage?

    func refreshHint() {
        let (data, room) = (layout.data, native != .ready)
        DispatchQueue.global(qos: .utility).async {
            var memory: UInt64 = 0
            var size = MemoryLayout<UInt64>.size
            sysctlbyname("hw.memsize", &memory, &size, nil, 0)
            let h = Hint.current(memoryGB: Int(memory >> 30), data: data, needsRoom: room)
            DispatchQueue.main.async { self.hint = h }
        }
    }

    func openBatterySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension") { NSWorkspace.shared.open(url) }
    }

    // MARK: From Play to the game

    func play() { begin(.game) }
    func runBenchmark() { if canBenchmark { begin(.benchmark) } }
    /// The native code and the shaders, without a start of the game.
    func prepare() { begin(.prepare) }

    private func begin(_ goal: Goal) {
        guard !busy, settings.gameDir != nil else { return }
        save()
        guard !GameRunner.isGameRunning else {
            exitMessage = "The game is already running. Only one copy can run at a time."
            onExit?(-1)
            return
        }
        self.goal = goal
        exitMessage = nil; crashReport = nil; crashBundle = nil; stopping = false
        // (The Mac stays awake while something is made or played; the display's sleep is the game's own matter.)
        activity = activity ?? ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Boletarian Apple")
        // (Looked at again: the folder may be on a disk that has gone, the app may be newer than the code.)
        checkGame { [weak self] in
            guard let self else { return }
            if let p = self.gameProblem { self.end(status: -1, message: p) } else { self.next() }
        }
    }

    /// The next thing between here and the goal.
    private func next() {
        guard native == .ready else { return build() }
        guard shadersReady == true else { return shaders() }
        switch goal {
        case .prepare: end(status: 0, message: nil)
        case .game: startGame()
        case .benchmark: startBenchmark()
        }
    }

    private func end(status: Int32, message: String?) {
        step = nil; running = false; stopping = false; benchmarking = false; benchmarkPlace = nil
        process = nil
        timer?.invalidate(); timer = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        exitMessage = message
        refreshHint()
        onExit?(status)
    }

    private func baseEnvironment(home: URL, game: URL) -> [String: String] {
        var e = ProcessInfo.processInfo.environment
        for (k, v) in LaunchSettings.base(layout: layout, home: home, game: game) { e[k] = v }
        return e
    }

    private func log(_ name: String) -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return layout.launcherLogs.appendingPathComponent("\(f.string(from: Date())) \(name).log")
    }

    /// The native code, from the player's own files (Resources/native/build_from_game.sh).
    private func build() {
        guard let game, let code = check?.code else { return end(status: -1, message: "The game folder could not be checked.") }
        guard let kit = try? String(contentsOf: layout.kit.appendingPathComponent("version.txt"), encoding: .utf8) else {
            return end(status: -1, message: "This copy of the app has no kit for the native code. Download it again.")
        }
        var e = ProcessInfo.processInfo.environment
        e["HOST"] = layout.game.path
        e["KIT"] = layout.kit.path
        e["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        let l = log("build")
        logURL = l
        step = Step(kind: .code, fraction: nil, started: Date(), detail: "reading the game's code")
        var why: String?
        try? FileManager.default.removeItem(at: layout.libraryKey)
        do {
            process = try GameRunner.start(URL(fileURLWithPath: "/bin/bash"), [layout.kit.appendingPathComponent("build_from_game.sh").path, game.path, layout.native.path],
                                           environment: e, directory: layout.data, log: l, line: { [weak self] text in
                guard let self, var s = self.step else { return }
                if let f = NativeBuild.read(line: text, into: &s) { why = f }
                if s != self.step { self.step = s }
            }, done: { [weak self] status in
                guard let self else { return }
                if self.stopping { return self.end(status: 0, message: nil) }
                guard status == 0 else {
                    let text = "The native game could not be built: \(why ?? "status \(status)")."
                    self.native = .failed(text)
                    return self.end(status: status, message: text)
                }
                try? NativeBuild.key(kitVersion: kit, code: code).write(to: self.layout.libraryKey, atomically: true, encoding: .utf8)
                self.native = .ready
                self.next()
            })
        } catch { end(status: -1, message: "The build could not start: \(error.localizedDescription)") }
    }

    /// The preparation writes how far it is into the one and ends when the other is there.
    private var prepareProgress: URL { layout.data.appendingPathComponent("prepare.progress") }
    private var prepareStop: URL { layout.data.appendingPathComponent("prepare.stop") }

    /// Every shader of the game, made for this Mac's graphics chip and macOS.
    private func shaders() {
        guard let game else { return end(status: -1, message: nil) }
        let progress = prepareProgress
        for f in [progress, prepareStop] { try? FileManager.default.removeItem(at: f) }
        Shaders.keepUnfinished(layout.shaders)
        var e = baseEnvironment(home: layout.data, game: game)
        // (After an update that only forgot the libraries' names the stores stay as they are.)
        if !onlyNames { e["VKM_ARCHIVE_COMPACT"] = "1" }
        onlyNames = false
        e["DS_COMPACT_PASS"] = String(Int(Date().timeIntervalSince1970))
        // (Not fewer for the memory: the preparation takes its jobs by the memory free itself. By 2 GB a worker an 18-core
        // Mac with 24 GB worked with 12 and had 22 GB free, 2026-12-26.)
        e["DS_NATIVE_PREPARE_THREADS"] = String(max(2, ProcessInfo.processInfo.processorCount - 1))
        let l = log("shaders")
        logURL = l
        step = Step(kind: .shaders, fraction: nil, started: Date(), detail: "reading the game's materials")
        do {
            process = try GameRunner.start(layout.game, ["--native-prepare", "--progress", progress.path], environment: e, directory: layout.data, log: l) { [weak self] status in
                guard let self else { return }
                self.timer?.invalidate(); self.timer = nil
                let skipped = self.stopping && self.skipShaders
                self.skipShaders = false
                if status == 0 {
                    do { try Shaders.takeNewStores(self.layout.shaders) } catch {
                        return self.end(status: -1, message: "The prepared shaders could not be put in place: \(error.localizedDescription)")
                    }
                    self.shadersReady = true
                    if self.stopping && !skipped { return self.end(status: 0, message: nil) }
                    self.stopping = false
                    return self.next()
                }
                Shaders.keepUnfinished(self.layout.shaders)
                if skipped {
                    self.stopping = false
                    self.step = nil
                    return self.goal == .benchmark ? self.startBenchmark() : self.startGame()
                }
                if !self.stopping { self.shadersFailed = true }
                self.end(status: self.stopping ? 0 : status, message: self.stopping ? nil : "The shaders could not be prepared (status \(status)). Try again; if it fails again, Skip appears beside Stop and starts the game without them.")
            }
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.step?.kind == .shaders, let t = try? String(contentsOf: progress, encoding: .utf8) else { return }
                    let f = Shaders.fraction(t)
                    if f != self.step?.fraction { self.step?.fraction = f }
                }
            }
        } catch { end(status: -1, message: "The shader preparation could not start: \(error.localizedDescription)") }
    }

    /// The shaders are left for later: the game makes those it needs while it is played (with pauses).
    private var skipShaders = false
    /// What comes after the code and the shaders, for the line under the progress.
    var after: String {
        switch goal {
        case .game: return "the game starts by itself"
        case .benchmark: return "the benchmark starts by itself"
        case .prepare: return "the game is ready to play"
        }
    }
    /// Only after a preparation that failed: a game without its shaders pauses at every new thing, so everyone waits for them.
    var canSkip: Bool { goal == .game && !stopping && shadersFailed }
    private var shadersFailed = false
    func skip() {
        guard step?.kind == .shaders, canSkip else { return }
        skipShaders = true
        stop()
    }

    private func startGame() {
        guard let game else { return end(status: -1, message: nil) }
        if settings.backUpSaves { try? saves.autoBackUp() }
        launch(home: layout.data, game: game, extra: [:], name: "game")
    }

    private func launch(home: URL, game: URL, extra: [String: String], name: String) {
        // (The game is this bundle's program, so it reads this app's defaults: the Metal HUD's switch, besides MTL_HUD_ENABLED.)
        UserDefaults.standard.set(settings.metalHUD, forKey: "MetalForceHudEnabled")
        var e = baseEnvironment(home: home, game: game)
        for (k, v) in settings.environment { e[k] = v }
        for (k, v) in extra { e[k] = v }
        let l = log(name)
        logURL = l
        step = nil
        started = Date()
        do {
            process = try GameRunner.start(layout.game, [], environment: e, directory: home, log: l) { [weak self] status in self?.finished(status) }
            running = true
            stopping = false
            prune()
            onStarted?()
        } catch { end(status: -1, message: "The game could not start: \(error.localizedDescription)") }
    }

    /// The launcher's own logs: the newest 40 stay.
    private func prune() {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: layout.launcherLogs.path)) ?? []).filter { $0.hasSuffix(".log") }.sorted()
        for n in names.dropLast(40) { try? fm.removeItem(at: layout.launcherLogs.appendingPathComponent(n)) }
    }

    /// Ends what runs: the game as its own Quit does, the build and the preparation as they are.
    func stop() {
        guard busy, !stopping, let process, process.isRunning else { return }
        stopping = true
        if step?.kind == .shaders {
            // (What it has made so far stays; it looks for this file.)
            FileManager.default.createFile(atPath: prepareStop.path, contents: nil)
        } else {
            process.terminate()
        }
    }

    // MARK: The benchmark

    private var benchmarkFile: URL { layout.benchmarkHome.appendingPathComponent("report.json") }

    /// The game with these settings in a home of its own: the player's prepared shaders, none of the player's saves. (Each
    /// run makes a hero of its own: the way through the game's menus is then always the same.)
    private func startBenchmark() {
        guard let game else { return end(status: -1, message: nil) }
        let fm = FileManager.default, home = layout.benchmarkHome
        do {
            try fm.createDirectory(at: home, withIntermediateDirectories: true)
            for n in ["saves", "report.json", "report.progress"] { try? fm.removeItem(at: home.appendingPathComponent(n)) }
            let link = home.appendingPathComponent("shaders")
            if (try? fm.destinationOfSymbolicLink(atPath: link.path)) != layout.shaders.path {
                try? fm.removeItem(at: link)
                try fm.createSymbolicLink(at: link, withDestinationURL: layout.shaders)
            }
            try fm.createDirectory(at: layout.shaders, withIntermediateDirectories: true)
        } catch { return end(status: -1, message: "The benchmark could not start: \(error.localizedDescription)") }
        benchmarking = true
        benchmarkPlace = nil
        benchmarkPower = PowerState.current()
        launch(home: home, game: game, extra: ["DS_PLAYER_BENCH": benchmarkFile.path], name: "benchmark")
        let progress = home.appendingPathComponent("report.progress")
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.benchmarking else { return }
                let p = (try? String(contentsOf: progress, encoding: .utf8)).flatMap(BenchmarkReport.progress)
                if p != self.benchmarkPlace { self.benchmarkPlace = p }
            }
        }
    }
    private var benchmarkPower: PowerState?

    private func finishBenchmark(_ status: Int32) {
        guard let data = try? Data(contentsOf: benchmarkFile), let run = BenchmarkRun.read(data) else {
            if stopping { return end(status: 0, message: nil) }
            let last = (try? String(contentsOf: layout.benchmarkHome.appendingPathComponent("report.progress"), encoding: .utf8)) ?? ""
            if let why = BenchmarkReport.failure(last) { return end(status: status, message: why) }
            return failed(status, home: layout.benchmarkHome, what: "The benchmark did not reach its end.")
        }
        let screen = NSScreen.main.map { s in
            String(format: "%.0fx%.0f at %d Hz", s.frame.width * s.backingScaleFactor, s.frame.height * s.backingScaleFactor, s.maximumFramesPerSecond)
        }
        let r = BenchmarkReport(run: run, system: .current(appVersion: appVersion), display: screen, power: benchmarkPower,
                                settings: settings.summary, cap: settings.cap == .thirty ? 30 : 60)
        let stamp = ISO8601DateFormatter().string(from: r.date).replacingOccurrences(of: ":", with: "-")
        let folder = layout.benchmarks.appendingPathComponent(stamp)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? r.text.write(to: folder.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
        try? r.json.write(to: folder.appendingPathComponent("report.json"), atomically: true, encoding: .utf8)
        benchmarkReport = r
        end(status: 0, message: nil)
    }

    /// The newest benchmark's report again (BOLETARIAN_SHOW=report, tests).
    func openNewestBenchmark() {
        guard let f = layout.newestBenchmark()?.appendingPathComponent("report.json"), let d = try? Data(contentsOf: f),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let run = o["run"],
              let r = (try? JSONSerialization.data(withJSONObject: run)).flatMap(BenchmarkRun.read) else { return }
        benchmarkReport = BenchmarkReport(run: r, system: .current(appVersion: appVersion), display: nil, power: nil, settings: settings.summary, cap: 60)
    }

    func shareBenchmark(_ r: BenchmarkReport) {
        let name = "benchmark-" + ISO8601DateFormatter().string(from: r.date).filter { $0 != ":" && $0 != "-" }
        let zip = try? ReportBundle.write(name: name, texts: ["report.txt": r.text, "report.json": r.json], copies: [], layout: layout)
        Self.hand(zip, to: r.issue(attachment: zip?.lastPathComponent))
    }

    /// Opens an issue's page with its zip ready: on the clipboard, and selected in a Finder window behind the browser.
    static func hand(_ zip: URL?, to issue: URL) {
        if let zip {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([zip as NSURL])
            NSWorkspace.shared.activateFileViewerSelecting([zip])
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (zip == nil ? 0 : 0.8)) { NSWorkspace.shared.open(issue) }
    }
    func openBenchmarks() { open(layout.benchmarks) }

    // MARK: The end of the game

    private func finished(_ status: Int32) {
        if benchmarking { return finishBenchmark(status) }
        if status == 0 || stopping { return end(status: 0, message: nil) }
        failed(status, home: layout.data, what: nil)
    }

    private func failed(_ status: Int32, home: URL, what: String?) {
        let session = layout.newestSession(in: home)
        func read(_ n: String) -> String? { session.flatMap { try? String(contentsOf: $0.appendingPathComponent(n), encoding: .utf8) } }
        let log = read("dsport.log").map { String($0.suffix(400_000)) } ?? logURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let crash = read("crash.txt")
        let (system, summary, since) = (SystemInfo.current(appVersion: appVersion), settings.summary, started.addingTimeInterval(-5))
        let minutes = Int(Date().timeIntervalSince(started) / 60)
        let make: @Sendable ([String]) -> CrashReport = { natives in
            CrashReport(status: status, crash: crash, log: log, session: session?.lastPathComponent, system: system, settings: summary, minutes: minutes, natives: natives)
        }
        let r = make([])
        crashReport = r
        showingCrashReport = true
        end(status: status, message: what.map { $0 + " " + r.summary } ?? r.summary)
        // macOS writes its own report some seconds after the end.
        let layout = layout
        Task.detached {
            let folder = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/DiagnosticReports")
            var natives: [String] = []
            for _ in 0..<(crash == nil && status > 128 ? 16 : 4) {
                natives = CrashReport.natives(in: folder, since: since)
                if !natives.isEmpty { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            let full = natives.isEmpty ? r : make(natives)
            let name = "crash-" + (session?.lastPathComponent ?? String(Int(Date().timeIntervalSince1970)))
            let zip = try? ReportBundle.write(name: name, texts: ["crash-report.md": full.report],
                                              copies: (session.map { s in ["dsport.log", "crash.txt"].map(s.appendingPathComponent) } ?? []) + [layout.settings], layout: layout)
            await MainActor.run {
                guard self.crashReport == r else { return }
                self.crashReport = full
                self.crashBundle = zip
            }
        }
    }

    func showLog() {
        guard let u = layout.newestSession() ?? logURL else { return openLogsFolder() }
        NSWorkspace.shared.activateFileViewerSelecting([u])
    }

    func openLogsFolder() { open(layout.logs) }

    private func open(_ folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func reportCrash() {
        guard let crashReport else { return }
        let i = crashReport.issue(attachment: crashBundle?.lastPathComponent)
        if !i.inline && crashBundle == nil { Self.copy(crashReport.report) }
        Self.hand(crashBundle, to: i.url)
    }
}
