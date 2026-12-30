// SPDX-License-Identifier: GPL-2.0-or-later
// The two things made once from the player's own game files: the native code (Resources/native/build_from_game.sh) and the
// prepared shaders (dsport --native-prepare). What they print, whether they are there, how far they are.
import Foundation

/// What `dsport --check-game <folder>` says.
struct GameCheck: Equatable {
    var app: URL?
    var id = "", version = "", region = ""
    /// The code's key: another executable makes another library.
    var code = ""
    var problem: String?

    init(output: String) {
        for line in output.split(separator: "\n") {
            guard let r = line.range(of: " = ") else { continue }
            let value = String(line[r.upperBound...])
            switch line[..<r.lowerBound] {
            case "app": app = URL(fileURLWithPath: value)
            case "id": id = value
            case "version": version = value
            case "region": region = value
            case "code": code = value
            case "problem": problem = value
            default: break
            }
        }
        if problem == nil && code.isEmpty { problem = "The game folder could not be checked." }
    }
    init(problem: String) { self.problem = problem }

    var line: String { "\(id)\(region.isEmpty ? "" : " (\(region))"), version \(version)" }
}

/// One of the steps between Play and the game, as the window shows it.
struct Step: Equatable {
    enum Kind: Equatable { case code, shaders }
    var kind: Kind
    /// 0...1, nil: not known yet.
    var fraction: Double?
    var started: Date
    /// What is being done, for the line under the title.
    var detail: String = ""

    var title: String { kind == .code ? "Building the native game" : "Preparing shaders" }

    /// Minutes left, from the pace so far; nil until enough is done to say.
    func minutesLeft(now: Date) -> Int? {
        guard let f = fraction, f >= 0.04, f < 1 else { return nil }
        let t = now.timeIntervalSince(started)
        guard t >= 15 else { return nil }
        return max(1, Int((t * (1 - f) / f / 60).rounded(.up)))
    }

    func line(now: Date) -> String {
        var s: [String] = []
        if let f = fraction { s.append("\(Int(f * 100))%") }
        if let m = minutesLeft(now: now) { s.append(m == 1 ? "about a minute left" : "about \(m) min left") }
        if s.isEmpty && !detail.isEmpty { s.append(detail) }
        return s.joined(separator: ", ")
    }
}

enum NativeBuild {
    /// The library fits when it was made by this kit from this game's code.
    static func key(kitVersion: String, code: String) -> String { "\(kitVersion.trimmingCharacters(in: .whitespacesAndNewlines)) \(code)" }

    static func ready(_ layout: Layout, code: String) -> Bool {
        guard let kit = try? String(contentsOf: layout.kit.appendingPathComponent("version.txt"), encoding: .utf8),
              let made = try? String(contentsOf: layout.libraryKey, encoding: .utf8) else { return false }
        return made == key(kitVersion: kit, code: code) && FileManager.default.fileExists(atPath: layout.library.path)
    }

    /// build_from_game.sh's lines: "step <name>", "progress <done>/<all>", "FAILED: <why>". The compile is nearly all of the
    /// time (the steps before it take under a minute): 3% for them, the rest by the C compiled.
    static func read(line: String, into step: inout Step) -> String? {
        if line.hasPrefix("step ") {
            switch line.dropFirst(5) {
            case "image": step.detail = "reading the game's code"
            case "lift": step.detail = "translating it"; step.fraction = 0.01
            case "compile": step.detail = "compiling"; step.fraction = 0.03; step.started = Date()
            case "link": step.detail = "putting it together"; step.fraction = 0.99
            default: break
            }
        } else if line.hasPrefix("progress ") {
            let p = line.dropFirst(9).split(separator: "/").compactMap { Double($0) }
            if p.count == 2, p[1] > 0 { step.fraction = 0.03 + 0.96 * min(1, p[0] / p[1]) }
        } else if line.hasPrefix("FAILED: ") {
            return String(line.dropFirst(8))
        }
        return nil
    }
}

enum Shaders {
    /// The preparation is for one translator, driver and set of switches: `dsport --translation-fingerprint` prints them as
    /// prepared.txt has them.
    static let keys = ["device", "driver", "translation", "pairs"]

    static func fields(_ text: String) -> [String: String] {
        var d: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let r = line.range(of: " = ") else { continue }
            let k = String(line[..<r.lowerBound])
            if keys.contains(k) { d[k] = String(line[r.upperBound...]) }
        }
        return d
    }

    static func ready(prepared: String, fingerprint: String) -> Bool {
        let a = fields(prepared), b = fields(fingerprint)
        return a.count == keys.count && a == b
    }

    /// Whether all that is missing are the names of the shaders' libraries, which an update of the game starts anew
    /// (`pairs = <number>.<the names' form>`): the same preparation for the same Mac, so nothing is to be compiled and the stores
    /// need no packing (36 s for 112 on an M3 Max).
    static func onlyNames(prepared: String, fingerprint: String) -> Bool {
        let a = fields(prepared), b = fields(fingerprint)
        func number(_ d: [String: String]) -> Substring { (d["pairs"] ?? "").prefix { $0 != "." } }
        return a.count == keys.count && b.count == keys.count && a["pairs"] != b["pairs"] && number(a) == number(b)
            && keys.allSatisfy { $0 == "pairs" || a[$0] == b[$0] }
    }

    /// The preparation's progress file: "<done> <of>" twice.
    static func fraction(_ text: String) -> Double? {
        let p = text.split(whereSeparator: { $0 == " " || $0 == "\n" }).compactMap { Double($0) }
        guard p.count >= 2, p[1] > 0 else { return nil }
        return min(1, p[0] / p[1])
    }

    /// A finished preparation leaves its packed stores beside the old ones, as <name>.new: put in their place.
    static func takeNewStores(_ shaders: URL) throws {
        let fm = FileManager.default, v = shaders.appendingPathComponent("vkmtl")
        for k in ["archive", "metallib"] {
            let new = v.appendingPathComponent(k + ".new"), now = v.appendingPathComponent(k), old = v.appendingPathComponent(k + ".old")
            guard fm.fileExists(atPath: new.path) else { continue }
            if fm.fileExists(atPath: old.path) { try fm.removeItem(at: old) }
            if fm.fileExists(atPath: now.path) { try fm.moveItem(at: now, to: old) }
            try fm.moveItem(at: new, to: now)
            try? fm.removeItem(at: old)
        }
    }

    /// What a preparation cut short left behind: the pipelines it had written go to the others, for the next one to find (an
    /// archive has its name only once it is whole). The libraries beside them are links to the store's own.
    static func keepUnfinished(_ shaders: URL) {
        let fm = FileManager.default, v = shaders.appendingPathComponent("vkmtl")
        let new = v.appendingPathComponent("archive.new"), now = v.appendingPathComponent("archive")
        try? fm.createDirectory(at: now, withIntermediateDirectories: true)
        for f in (try? fm.contentsOfDirectory(at: new, includingPropertiesForKeys: nil)) ?? [] where f.pathExtension == "mtl4archive" {
            try? fm.moveItem(at: f, to: now.appendingPathComponent(f.lastPathComponent))
        }
        for k in ["archive.new", "metallib.new"] { try? fm.removeItem(at: v.appendingPathComponent(k)) }
    }
}
