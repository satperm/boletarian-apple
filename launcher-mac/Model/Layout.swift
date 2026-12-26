// SPDX-License-Identifier: GPL-2.0-or-later
// Where the launcher's things are. After iss_mac_port's launcher/Model/Layout.swift.
import Foundation

struct Layout {
    /// "Boletarian Apple.app": the game's program and the kit that builds the native code (nothing is written there).
    let bundle: URL
    /// Settings, saves, logs, prepared shaders and the native code: ~/Library/Application Support/Boletarian Apple
    /// (BOLETARIAN_DATA: another folder, for tests).
    let data: URL

    static let name = "Boletarian Apple"

    init(bundle: URL, env: [String: String] = ProcessInfo.processInfo.environment) {
        self.bundle = bundle
        data = env["BOLETARIAN_DATA"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/\(Self.name)")
    }

    var game: URL { bundle.appendingPathComponent("Contents/MacOS/dsport") }
    var kit: URL { bundle.appendingPathComponent("Contents/Resources/native") }
    var settings: URL { data.appendingPathComponent("launcher.conf") }
    var controls: URL { data.appendingPathComponent("controls.txt") }
    var saves: URL { data.appendingPathComponent("saves") }
    var saveBackups: URL { data.appendingPathComponent("Save Backups") }
    var logs: URL { data.appendingPathComponent("logs") }
    var launcherLogs: URL { logs.appendingPathComponent("launcher") }
    var benchmarks: URL { logs.appendingPathComponent("Benchmarks") }
    var reports: URL { logs.appendingPathComponent("Reports") }
    var shaders: URL { data.appendingPathComponent("shaders") }
    var native: URL { data.appendingPathComponent("native") }
    var library: URL { native.appendingPathComponent("liblifted.dylib") }
    /// What the library was made from (NativeBuild.key).
    var libraryKey: URL { native.appendingPathComponent("built-from.txt") }
    /// The benchmark's own home: its shaders are the player's, its saves are not.
    var benchmarkHome: URL { data.appendingPathComponent("benchmark") }

    /// The last sessions' folders, the player's and the benchmark's, the newest first.
    func sessions(_ n: Int = 12) -> [URL] {
        let all = [logs, benchmarkHome.appendingPathComponent("logs")].flatMap { f in
            ((try? FileManager.default.contentsOfDirectory(atPath: f.path)) ?? []).filter { $0.hasPrefix("2") }.map(f.appendingPathComponent)
        }
        return Array(all.filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("dsport.log").path) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }.prefix(n))
    }

    func newestBenchmark() -> URL? {
        ((try? FileManager.default.contentsOfDirectory(atPath: benchmarks.path)) ?? []).filter { $0.hasPrefix("2") }.max().map(benchmarks.appendingPathComponent)
    }

    /// The newest session folder of the game's logs (named by its time, UTC).
    func newestSession(in home: URL? = nil) -> URL? {
        let folder = home?.appendingPathComponent("logs") ?? logs
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.first?.isNumber == true && $0.contains("-") }.sorted().last.map { folder.appendingPathComponent($0) }
    }
}

/// Where the game keeps its own pictures: `sce_sys` of the folder the player chose, or of a folder in it (`app0` as a rule;
/// the game itself takes either, and with the outer one chosen the launcher had no picture until 2026-12-26).
enum GameArtFolder {
    static func find(_ game: URL) -> URL {
        let fm = FileManager.default, own = game.appendingPathComponent("sce_sys")
        if fm.fileExists(atPath: own.path) { return own }
        let inner = ((try? fm.contentsOfDirectory(at: game, includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }
        return inner.map { $0.appendingPathComponent("sce_sys") }.first { fm.fileExists(atPath: $0.path) } ?? own
    }
}
