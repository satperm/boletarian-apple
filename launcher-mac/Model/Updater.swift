// SPDX-License-Identifier: GPL-2.0-or-later
// Updates from the project's GitHub releases: the list of releases, the choice of the newest, the download checked by the
// SHA-256 GitHub states for it, the new app checked and put in the old one's place. Nothing about the player or the Mac is
// sent; nothing is installed without the player's click.
import CryptoKit
import Foundation

struct AppVersion: Comparable, Equatable, CustomStringConvertible {
    var numbers: [Int]
    /// "beta.2" of 0.2.0-beta.2: older than 0.2.0 itself.
    var suffix: String

    init?(_ text: String) {
        var t = Substring(text)
        if t.first == "v" { t = t.dropFirst() }
        let parts = t.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let n = parts[0].split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard (2...4).contains(n.count), n.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
        numbers = n.map { $0! }
        suffix = parts.count > 1 ? String(parts[1]) : ""
    }

    static func < (a: AppVersion, b: AppVersion) -> Bool {
        for i in 0..<max(a.numbers.count, b.numbers.count) {
            let (x, y) = (i < a.numbers.count ? a.numbers[i] : 0, i < b.numbers.count ? b.numbers[i] : 0)
            if x != y { return x < y }
        }
        if a.suffix.isEmpty || b.suffix.isEmpty { return !a.suffix.isEmpty && b.suffix.isEmpty }
        return a.suffix.compare(b.suffix, options: .numeric) == .orderedAscending
    }
    static func == (a: AppVersion, b: AppVersion) -> Bool { !(a < b) && !(b < a) }

    var description: String { numbers.map(String.init).joined(separator: ".") + (suffix.isEmpty ? "" : "-" + suffix) }
}

struct AppUpdate: Equatable {
    var version: AppVersion
    var notes: String
    var page: URL
    var zip: URL
    var size: Int
    var sha256: String

    /// The newest release after `current` in GitHub's list, with an app to download whose checksum GitHub states. Pre-releases
    /// count (the first versions are); drafts don't.
    static func newest(in data: Data, after current: AppVersion) -> AppUpdate? {
        guard let list = try? JSONDecoder().decode([Entry].self, from: data) else { return nil }
        return list.compactMap(\.update).filter { $0.version > current }.max { $0.version < $1.version }
    }

    private struct Entry: Decodable {
        struct Asset: Decodable {
            var name: String
            var size: Int
            var digest: String?
            var browser_download_url: URL
        }
        var tag_name: String
        var draft: Bool
        var body: String?
        var html_url: URL
        var assets: [Asset]

        var update: AppUpdate? {
            guard !draft, let v = AppVersion(tag_name),
                  let a = assets.first(where: { $0.name.hasPrefix("Boletarian-Apple-") && $0.name.hasSuffix(".zip") }),
                  let d = a.digest?.lowercased(), d.hasPrefix("sha256:"), d.count == 71 else { return nil }
            return AppUpdate(version: v, notes: body ?? "", page: html_url, zip: a.browser_download_url, size: a.size, sha256: String(d.dropFirst(7)))
        }
    }
}

struct UpdateError: LocalizedError, Equatable {
    var errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

enum Updater {
    static let page = URL(string: "https://github.com/satperm/boletarian-apple/releases")!
    static let bundleID = "io.github.satperm.boletarian-apple"
    /// BOLETARIAN_RELEASES: another list, for tests.
    static let list = ProcessInfo.processInfo.environment["BOLETARIAN_RELEASES"].flatMap(URL.init(string:))
        ?? URL(string: "https://api.github.com/repos/satperm/boletarian-apple/releases?per_page=20")!

    /// Once a day is enough without being asked.
    static func due(last: Date?, now: Date = Date()) -> Bool { last.map { now.timeIntervalSince($0) > 20 * 3600 || $0 > now } ?? true }

    static func session() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.httpAdditionalHeaders = ["User-Agent": "Boletarian-Apple"]
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }

    static func check(after current: AppVersion) async throws -> AppUpdate? {
        var r = URLRequest(url: list)
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session().data(for: r)
        if let h = response as? HTTPURLResponse, h.statusCode != 200 {
            throw UpdateError(h.statusCode == 404 ? "No releases were found." : "GitHub answered with status \(h.statusCode). Try again later.")
        }
        return AppUpdate.newest(in: data, after: current)
    }

    static func sha256(of file: URL) throws -> String {
        let f = try FileHandle(forReadingFrom: file)
        defer { try? f.close() }
        var h = SHA256()
        while let d = try f.read(upToCount: 4 << 20), !d.isEmpty { h.update(data: d) }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Why the app cannot be replaced where it is, or nil.
    static func obstacle(bundle: URL) -> String? {
        if bundle.path.contains("/AppTranslocation/") { return "Move the app to Applications first: macOS runs it from a read-only copy where it is now." }
        let fm = FileManager.default
        if bundle.pathExtension != "app" || !fm.isWritableFile(atPath: bundle.deletingLastPathComponent().path) || !fm.isWritableFile(atPath: bundle.path) {
            return "The app's folder cannot be written to. Download the new version by hand."
        }
        return nil
    }

    /// The app of a downloaded zip, looked at closely: the checksum, one app of ours of that version, whole by its signature.
    static func unpack(_ zip: URL, update: AppUpdate, into folder: URL) throws -> URL {
        guard try sha256(of: zip) == update.sha256 else { throw UpdateError("The download is damaged (its checksum is wrong). Try again.") }
        let out = folder.appendingPathComponent("new")
        guard Shell.run(["/usr/bin/ditto", "-x", "-k", zip.path, out.path]).status == 0 else { throw UpdateError("The download could not be unpacked.") }
        let app = out.appendingPathComponent("\(Layout.name).app")
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard info?["CFBundleIdentifier"] as? String == bundleID,
              let v = (info?["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init), v == update.version,
              FileManager.default.isExecutableFile(atPath: app.appendingPathComponent("Contents/MacOS/dsport").path) else {
            throw UpdateError("The download is not the app of version \(update.version).")
        }
        guard Shell.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app.path]).status == 0 else { throw UpdateError("The downloaded app is not whole (its signature does not hold).") }
        return app
    }

    /// The new app in the old one's place, in one step: a failure leaves the old one there.
    static func replace(_ bundle: URL, with app: URL) throws {
        _ = try FileManager.default.replaceItemAt(bundle, withItemAt: app)
    }

    /// Opens the app once this process has ended.
    static func reopen(_ bundle: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "n=0; while kill -0 \"$1\" 2>/dev/null && [ $n -lt 150 ]; do sleep 0.2; n=$((n+1)); done; exec /usr/bin/open \"$2\"", "sh", String(getpid()), bundle.path]
        try p.run()
    }
}
