// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-FileCopyrightText: Copyright 2026 satperm
// SPDX-License-Identifier: GPL-2.0-or-later
// What the launcher shows when the game stops with an error: a plain summary, and a report for a GitHub issue. After
// iss_mac_port's launcher/Model/CrashReport.swift and NativeCrash.swift.
import Foundation

struct CrashReport: Equatable {
    static let newIssue = URL(string: "https://github.com/satperm/boletarian-apple/issues/new")!
    static let maxLine = 300, crashLines = 40, problemLines = 20, tailLines = 30
    /// GitHub's new-issue links stop working somewhere above 8,000 characters.
    static let maxIssueURL = 7_500

    let summary: String
    let report: String

    /// The runtime's crash.txt of the session (its first line names the fault), its dsport.log, macOS's own crash reports.
    init(status: Int32, crash: String?, log: String, session: String?, system: SystemInfo, settings: [String], minutes: Int?,
         natives: [String] = [], home: String = NSHomeDirectory()) {
        let first = crash?.split(separator: "\n").first.map(String.init)
        if let first {
            summary = "The game stopped: " + Self.cut(Self.redact(first, home: home), 160)
        } else if status == 137 || status == 9 {
            summary = "macOS ended the game (signal 9). The usual reason is memory: close other programs, or restart the Mac."
        } else if status > 128 && status < 160 {
            summary = "The game stopped unexpectedly (signal \(status - 128))."
        } else {
            summary = "The game stopped with status \(status)."
        }
        let lines = log.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        let problems = Self.problems(in: log)
        func block(_ title: String, _ text: [String]) -> String {
            guard !text.isEmpty else { return "" }
            return "<details><summary>\(title)</summary>\n\n```\n" + text.map { Self.cut(Self.redact($0, home: home), Self.maxLine) }.joined(separator: "\n") + "\n```\n</details>\n\n"
        }
        var t = "**\(Layout.name) \(system.appVersion): crash report**\n\n- Mac: \(system.line)\n- Settings: \(settings.joined(separator: ", "))\n- Exit status: \(status)\n"
        if let minutes { t += "- Played: \(minutes) min\n" }
        if let session { t += "- Session: \(session)\n" }
        t += "- Cause: \(first.map { Self.redact($0, home: home) } ?? "(no crash.txt)")\n"
        for n in natives { t += "- macOS crash report: \(Self.redact(n, home: home))\n" }
        t += "\n"
        t += block("crash.txt", Array((crash ?? "").split(separator: "\n").prefix(Self.crashLines).map(String.init)))
        t += block("Warnings and errors", problems)
        t += block("The end of the log", lines.suffix(Self.tailLines))
        report = t
    }

    /// The log's warnings and errors ("[ 1234.5][thread] W: text"), the last ones, each text once.
    static func problems(in log: String) -> [String] {
        var out: [String] = [], seen = Set<String>()
        for l in log.split(separator: "\n", omittingEmptySubsequences: true).reversed().map(String.init) {
            guard let r = l.range(of: "] E: ") ?? l.range(of: "] W: ") else { continue }
            if seen.insert(String(l[r.upperBound...].prefix(60))).inserted { out.append(l) }
            if out.count == problemLines { break }
        }
        return out.reversed()
    }

    static func link(title: String, body: String, labels: String? = nil) -> URL {
        var c = URLComponents(url: newIssue, resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "title", value: title), URLQueryItem(name: "body", value: body)] + (labels.map { [URLQueryItem(name: "labels", value: $0)] } ?? [])
        // (A "+" in a query is a space to GitHub.)
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }

    static func attach(_ file: String) -> String {
        "**Logs:** please drag `\(file)` here from the Finder window that has opened (or press ⌘V), then remove this line.\n\n"
    }

    /// A new issue with the report filled in, or, when the link cannot hold it, with its head: the rest is in the zip, or, without
    /// one, on the clipboard (`inline` false).
    func issue(title: String? = nil, attachment: String? = nil) -> (url: URL, inline: Bool) {
        let ask = "**What were you doing when it happened?**\n\n\n\n" + (attachment.map(Self.attach) ?? "")
        func url(_ body: String) -> URL { Self.link(title: title ?? "Crash: " + String(summary.prefix(90)), body: body, labels: "crash") }
        let full = url(ask + report)
        if full.absoluteString.count <= Self.maxIssueURL { return (full, true) }
        let head = report.components(separatedBy: "<details>").first ?? ""
        return (url(ask + head + (attachment == nil ? "(The crash report is on the clipboard: please paste it here, and attach the session's dsport.log, zipped.)\n" : "")), false)
    }

    static func cut(_ s: String, _ n: Int) -> String { s.count > n ? String(s.prefix(n)) + " …" : s }

    /// The home folder and any other /Users/<name> become ~, so reports carry no names.
    static func redact(_ text: String, home: String) -> String {
        guard text.contains("/Users/") || text.contains("\\/Users\\/") else { return text }
        let plain = text.replacingOccurrences(of: "\\/", with: "/")
        let r = home.isEmpty ? plain : plain.replacingOccurrences(of: home, with: "~")
        return r.replacingOccurrences(of: #"/Users/[^/\s:"]+"#, with: "~", options: .regularExpression)
    }

    /// One line of a macOS crash report (.ips: a JSON line, then a JSON object) of the game's program.
    static func native(ips text: String, file: String) -> String? {
        guard let nl = text.firstIndex(of: "\n"),
              let body = (try? JSONSerialization.jsonObject(with: Data(text[text.index(after: nl)...].utf8))) as? [String: Any],
              (body["procName"] as? String)?.hasPrefix("dsport") == true else { return nil }
        var parts: [String] = []
        if let e = body["exception"] as? [String: Any] {
            parts.append((e["type"] as? String ?? "exception") + ((e["signal"] as? String).map { " (\($0))" } ?? ""))
            if let s = e["subtype"] as? String { parts.append(s) }
        }
        if let t = body["termination"] as? [String: Any], let i = t["indicator"] as? String { parts.append(i) }
        return "\(parts.isEmpty ? "unknown" : parts.joined(separator: ", ")) (\(file))"
    }

    /// The game's .ips reports written since `since`.
    static func natives(in folder: URL, since: Date) -> [String] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("dsport") && $0.hasSuffix(".ips") }.compactMap { n in
            let u = folder.appendingPathComponent(n)
            guard let d = (try? fm.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date, d >= since else { return nil }
            return (try? String(contentsOf: u, encoding: .utf8)).flatMap { native(ips: $0, file: n) }
        }
    }
}
