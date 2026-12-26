// SPDX-License-Identifier: GPL-2.0-or-later
// The benchmark's report: the game's own measurements at the start of every level (crates/runtime/src/playerbench.rs, a JSON file), what
// limits the Mac there, and the text for the window and for GitHub. After iss_mac_port's launcher/Model/DetailedBenchmark.swift.
import Foundation

struct BenchmarkRun: Codable, Equatable {
    struct Thread: Codable, Equatable {
        var name: String
        var percent: Double
    }
    struct Scene: Codable, Equatable {
        var place: String
        var seconds, fps, low1, low01, p50, p95, p99, max: Double
        var frames, over33, over50: Int
        /// The GPU's busy time of a frame (ms), and its share of the time (%).
        var gpu_ms, gpu_busy: Double
        var cpu_cores, cpu_watts: Double
        var footprint_mb: Int
        var threads: [Thread]
    }
    var version: Int
    var places: Int
    var swap_before_mb, swap_after_mb: Int
    var thermal_before, thermal_after, pressure: Int
    var scenes: [Scene]

    static func read(_ data: Data) -> BenchmarkRun? {
        guard let r = try? JSONDecoder().decode(BenchmarkRun.self, from: data), !r.scenes.isEmpty else { return nil }
        return r
    }

    /// Over all places: the mean time of a frame, as a rate (so a slow place counts for what it is).
    var fps: Double {
        let ms = scenes.map { 1000 / Swift.max($0.fps, 0.01) }
        return 1000 * Double(ms.count) / Swift.max(ms.reduce(0, +), 0.001)
    }
    var low1: Double { scenes.map(\.low1).min() ?? 0 }
    var peakMB: Int { scenes.map(\.footprint_mb).max() ?? 0 }
}

struct BenchmarkReport {
    var run: BenchmarkRun
    var system: SystemInfo
    var display: String?
    var power: PowerState?
    var settings: [String]
    var cap: Int
    var date = Date()

    enum Limit: String { case cap = "the frame rate cap", gpu = "GPU", cpu = "CPU", both = "GPU and CPU alike" }

    /// What holds the frame rate at a place. The GPU's busy share decides: over 90% it has no time left, under 75% it waits for
    /// the processor's side.
    static func limit(_ s: BenchmarkRun.Scene, cap: Int) -> Limit {
        if s.fps >= Double(cap) * 0.975 { return .cap }
        if s.gpu_busy >= 90 { return .gpu }
        return s.gpu_busy < 75 ? .cpu : .both
    }

    var limits: [Limit] { run.scenes.map { Self.limit($0, cap: cap) } }

    var verdict: String {
        let l = limits
        if l.allSatisfy({ $0 == .cap }) { return "This Mac holds \(cap) FPS everywhere measured." }
        let slow = l.filter { $0 != .cap }
        if slow.allSatisfy({ $0 == .gpu }) { return "The graphics chip is the limit. MetalFX gives more frames, frame interpolation more smoothness." }
        if slow.allSatisfy({ $0 == .cpu }) { return "The processor is the limit. A lower resolution would not help; frame interpolation makes motion smoother." }
        return "The graphics chip and the processor share the limit, by the place."
    }

    var notes: [String] {
        var n: [String] = []
        let peak = Double(run.peakMB) / 1024
        n.append(String(format: "Memory: %.1f GB at most, of %d", peak, system.memoryGB)
                 + (run.pressure >= 4 ? ", pressure critical" : run.pressure >= 2 ? ", pressure high" : ", pressure normal")
                 + (run.swap_after_mb > run.swap_before_mb + 256 ? String(format: ", swap grew by %.1f GB", Double(run.swap_after_mb - run.swap_before_mb) / 1024) : ""))
        n.append(run.thermal_after == 0 ? "Heat: no throttling" : "Heat: macOS lowered the clocks (level \(run.thermal_after))")
        if run.scenes.count < run.places { n.append("Only \(run.scenes.count) of \(run.places) places were measured") }
        return n
    }

    static func f1(_ v: Double) -> String { String(format: "%.1f", v) }

    private func pad(_ s: String, _ n: Int, right: Bool = false) -> String {
        let k = max(0, n - s.count)
        return right ? String(repeating: " ", count: k) + s : s + String(repeating: " ", count: k)
    }

    /// The table: a line a place.
    var table: String {
        let head = ["place", "FPS", "1% low", "frame p50", "p99 ms", ">33 ms", "GPU ms", "GPU", "CPU cores", "limit"]
        let rows = zip(run.scenes, limits).map { s, l in
            [s.place, Self.f1(s.fps), Self.f1(s.low1), Self.f1(s.p50), Self.f1(s.p99), "\(s.over33)", Self.f1(s.gpu_ms),
             String(format: "%.0f%%", s.gpu_busy), Self.f1(s.cpu_cores), l == .cap ? "cap" : l == .both ? "both" : l.rawValue]
        }
        let all = [head] + rows
        let w = head.indices.map { c in all.map { $0[c].count }.max() ?? 0 }
        return all.map { r in r.indices.map { pad(r[$0], w[$0], right: $0 > 0 && $0 < r.count - 1) }.joined(separator: "  ").trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
    }

    var text: String {
        var l = ["\(Layout.name) benchmark, \(ISO8601DateFormatter().string(from: date))",
                 "\(Self.f1(run.fps)) FPS over \(run.scenes.count) places. \(verdict)", "", table, ""]
        l += notes
        if let busy = run.scenes.min(by: { $0.fps < $1.fps })?.threads.prefix(4), !busy.isEmpty {
            l.append("Busiest threads at the slowest place (% of a core): " + busy.map { "\($0.name) \(Int($0.percent))" }.joined(separator: ", "))
        }
        let watts = run.scenes.map(\.cpu_watts).max() ?? 0
        if watts > 0 { l.append("CPU power: \(Self.f1(watts)) W at most") }
        l += ["Mac: \(system.line)"]
        if let display { l.append("Display: \(display)") }
        if let power { l.append("Power: \(power.line)") }
        l.append("Settings: " + settings.joined(separator: ", "))
        l.append("Version: \(system.appVersion)")
        return l.joined(separator: "\n") + "\n"
    }

    /// Everything as JSON, for comparing Macs.
    var json: String {
        struct File: Codable {
            var app, date, chip, model, macOS: String
            var cpuCores: Int, gpuCores: Int?, memoryGB: Int
            var display, power: String?
            var settings: [String]
            var cap: Int
            var fps: Double
            var limits: [String]
            var run: BenchmarkRun
        }
        let f = File(app: system.appVersion, date: ISO8601DateFormatter().string(from: date), chip: system.chip, model: system.model, macOS: system.macOS,
                     cpuCores: system.cpuCores, gpuCores: system.gpuCores, memoryGB: system.memoryGB, display: display, power: power?.line,
                     settings: settings, cap: cap, fps: (run.fps * 100).rounded() / 100, limits: limits.map(\.rawValue), run: run)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return ((try? e.encode(f)).map { String(decoding: $0, as: UTF8.self) } ?? "{}") + "\n"
    }

    /// A new GitHub issue with the report filled in: the player looks at it and presses Submit.
    var issueURL: URL? { issue(attachment: nil) }
    func issue(attachment: String?) -> URL {
        CrashReport.link(title: "Benchmark: \(system.chip), \(system.memoryGB) GB, \(Self.f1(run.fps)) FPS",
                         body: (attachment.map(CrashReport.attach) ?? "") + "```\n\(text)```\n", labels: "benchmark")
    }

    /// The benchmark's step the game writes beside its report: "<n> <of> <place>" (0: before the first), or
    /// "failed <why>".
    static func progress(_ text: String) -> String? {
        let p = text.split(separator: " ", maxSplits: 2)
        guard p.count == 3, let n = Int(p[0]), let all = Int(p[1]) else { return nil }
        if n == 0 { return p[2].trimmingCharacters(in: .whitespacesAndNewlines) }
        return "place \(n) of \(all), \(p[2].trimmingCharacters(in: .whitespacesAndNewlines))"
    }
    static func failure(_ text: String) -> String? {
        text.hasPrefix("failed ") ? String(text.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }
}
