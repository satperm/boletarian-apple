// SPDX-License-Identifier: GPL-2.0-or-later
// A report of a problem without a crash (a wrong picture, stutter, sound), and the zip that goes with every report. GitHub
// takes files only from the player's own browser: the issue opens filled in, the zip waits on the clipboard and in Finder.
import Foundation

struct ProblemReport {
    enum Kind: String, CaseIterable {
        case picture = "Picture", speed = "Speed or stutter", sound = "Sound", controls = "Controls", other = "Something else"
    }
    var kind = Kind.picture
    /// What the player wrote.
    var text = ""
    var place = ""
    var system: SystemInfo
    var settings: [String]
    var session: String?
    var log = ""
    /// The newest benchmark's text, when it goes along.
    var benchmark: String?
    var home = NSHomeDirectory()

    var title: String {
        let first = text.split(separator: "\n").first.map(String.init) ?? kind.rawValue
        return "\(kind.rawValue): " + CrashReport.cut(first, 90)
    }

    /// `short`: without the log's lines, for a link that would be too long.
    func body(attachment: String?, short: Bool = false) -> String {
        var t = (text.isEmpty ? "**What happened?**\n\n" : text) + "\n\n"
        if !place.isEmpty { t += "**Where in the game:** \(place)\n\n" }
        if let attachment { t += CrashReport.attach(attachment) }
        t += "- Mac: \(system.line)\n- Version: \(system.appVersion)\n- Settings: \(settings.joined(separator: ", "))\n"
        if let session { t += "- Session: \(session)\n" }
        if let b = benchmark?.split(separator: "\n").dropFirst().first { t += "- Benchmark: \(b)\n" }
        let problems = CrashReport.problems(in: log).suffix(12).map { CrashReport.cut(CrashReport.redact($0, home: home), 200) }
        if !short, !problems.isEmpty { t += "\n<details><summary>Warnings and errors</summary>\n\n```\n" + problems.joined(separator: "\n") + "\n```\n</details>\n" }
        return t
    }

    func issue(attachment: String?) -> URL {
        let labels = kind == .speed ? "bug,performance" : "bug"
        let full = CrashReport.link(title: title, body: body(attachment: attachment), labels: labels)
        if full.absoluteString.count <= CrashReport.maxIssueURL { return full }
        let short = CrashReport.link(title: title, body: body(attachment: attachment, short: true), labels: labels)
        if short.absoluteString.count <= CrashReport.maxIssueURL { return short }
        var cut = self
        cut.text = String(text.prefix(600)) + " … (the whole text is in the attached report.md)"
        cut.place = String(place.prefix(100))
        return CrashReport.link(title: title, body: cut.body(attachment: attachment, short: true), labels: labels)
    }
}

/// A zip for an issue, in logs/Reports: texts, and copies of logs without the player's name; nothing leaves the Mac by itself.
enum ReportBundle {
    static let maxLog = 8_000_000

    static func write(name: String, texts: [String: String], copies: [URL], layout: Layout, home: String = NSHomeDirectory()) throws -> URL {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("boletarian-\(UUID().uuidString)/\(name)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging.deletingLastPathComponent()) }
        for (n, t) in texts { try CrashReport.redact(t, home: home).write(to: staging.appendingPathComponent(n), atomically: true, encoding: .utf8) }
        for u in copies {
            // (Not every byte of a log has to be good UTF-8; the end of a long one is what tells.)
            guard let d = try? Data(contentsOf: u) else { continue }
            let t = String(decoding: d.suffix(maxLog), as: UTF8.self)
            try CrashReport.redact(t, home: home).write(to: staging.appendingPathComponent(u.lastPathComponent), atomically: true, encoding: .utf8)
        }
        try fm.createDirectory(at: layout.reports, withIntermediateDirectories: true)
        let zip = layout.reports.appendingPathComponent(name + ".zip")
        try? fm.removeItem(at: zip)
        let r = Shell.run(["/usr/bin/ditto", "-c", "-k", "--norsrc", "--noextattr", "--noqtn", "--keepParent", staging.path, zip.path])
        guard r.status == 0 else { throw CocoaError(.fileWriteUnknown) }
        func made(_ u: URL) -> Date { (try? fm.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date ?? .distantPast }
        let zips = ((try? fm.contentsOfDirectory(at: layout.reports, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "zip" }.sorted { made($0) < made($1) }
        for old in zips.dropLast(20) { try? fm.removeItem(at: old) }
        return zip
    }
}
