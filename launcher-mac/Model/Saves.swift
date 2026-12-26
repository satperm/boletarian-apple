// SPDX-License-Identifier: GPL-2.0-or-later
// Save backups: copies of <data>/saves in "Save Backups/<date> <name>/saves". After iss_mac_port's launcher/Model/Saves.swift.
import Foundation

struct SaveBackup: Identifiable, Equatable {
    let url: URL
    let date: Date
    let bytes: Int64
    var id: URL { url }
    var name: String { url.lastPathComponent }
    /// Made by the launcher before a start (only the newest SaveStore.autoKeep stay).
    var isAuto: Bool { name.hasSuffix(" auto") }
}

struct SaveStore {
    let saves: URL
    let backups: URL
    static let autoKeep = 10
    /// The folder the game keeps its saves in, under saves/: user 1, the European release's id (the American copy runs as it).
    static let title = "1/PPSA01341"

    init(layout: Layout) { saves = layout.saves; backups = layout.saveBackups }
    init(saves: URL, backups: URL) { self.saves = saves; self.backups = backups }

    private var files: FileManager { .default }

    var hasSaves: Bool { Self.size(of: saves) > 0 }

    func list() -> [SaveBackup] {
        let names = (try? files.contentsOfDirectory(at: backups, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return names.compactMap { url in
            let data = url.appendingPathComponent("saves")
            guard files.fileExists(atPath: data.path) else { return nil }
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return SaveBackup(url: url, date: date, bytes: Self.size(of: data))
        }.sorted { $0.name > $1.name }
    }

    /// A copy of the current saves; nil when there are none.
    @discardableResult
    func backUp(label: String) throws -> SaveBackup? {
        guard hasSaves else { return nil }
        try files.createDirectory(at: backups, withIntermediateDirectories: true)
        let stamp = Self.stamp.string(from: Date())
        let clean = label.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        let base = clean.isEmpty ? stamp : "\(stamp) \(clean)"
        var folder = backups.appendingPathComponent(base), n = 2
        while files.fileExists(atPath: folder.path) {
            folder = backups.appendingPathComponent("\(stamp) (\(n))" + (clean.isEmpty ? "" : " \(clean)"))
            n += 1
        }
        // (Whole or not at all: copied under another name first.)
        let part = backups.appendingPathComponent(".part-\(UUID().uuidString)")
        do {
            try files.createDirectory(at: part, withIntermediateDirectories: true)
            try files.copyItem(at: saves, to: part.appendingPathComponent("saves"))
            try files.moveItem(at: part, to: folder)
        } catch {
            try? files.removeItem(at: part)
            throw error
        }
        return SaveBackup(url: folder, date: Date(), bytes: Self.size(of: folder.appendingPathComponent("saves")))
    }

    /// Before a start: a backup marked "auto" when the saves changed since the newest backup; the newest autoKeep of them stay.
    func autoBackUp() throws {
        if let newest = list().first, Self.same(saves, newest.url.appendingPathComponent("saves")) { return }
        try backUp(label: "auto")
        for old in list().filter(\.isAuto).dropFirst(Self.autoKeep) { try? files.removeItem(at: old.url) }
    }

    /// The current saves are backed up first, then the backup's take their place.
    func restore(_ backup: SaveBackup) throws { try replace(with: backup.url.appendingPathComponent("saves"), label: "before restore") }

    /// The saves found in `folder` (this port's own, another copy's, or a folder of the game's save folders).
    func importSaves(from folder: URL) throws {
        guard let title = Self.titleFolder(in: folder) else { throw SaveError.noSaves(folder.lastPathComponent) }
        let part = backups.appendingPathComponent(".import-\(UUID().uuidString)")
        defer { try? files.removeItem(at: part) }
        let to = part.appendingPathComponent(Self.title)
        try files.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(at: title, to: to)
        try replace(with: part, label: "before import")
    }

    private func replace(with folder: URL, label: String) throws {
        let new = saves.deletingLastPathComponent().appendingPathComponent(".saves-new-\(UUID().uuidString)")
        defer { try? files.removeItem(at: new) }
        try files.createDirectory(at: saves.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(at: folder, to: new)
        if hasSaves, try backUp(label: label) == nil { throw SaveError.noBackup }
        if files.fileExists(atPath: saves.path) { try files.removeItem(at: saves) }
        try files.moveItem(at: new, to: saves)
    }

    /// The current saves are backed up, then taken away: the game starts from its title screen.
    func startNewGame() throws {
        guard try backUp(label: "before new game") != nil else { throw SaveError.noBackup }
        try files.removeItem(at: saves)
    }

    func delete(_ backup: SaveBackup) throws { try files.removeItem(at: backup.url) }

    /// The folder that holds the game's save folders (SAVEDATA0PlayerProfile0 ...), at or a few folders under `folder`.
    static func titleFolder(in folder: URL, depth: Int = 5) -> URL? {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        if names.contains(where: { $0.hasPrefix("SAVEDATA0") }) { return folder }
        guard depth > 0 else { return nil }
        // (The saves in use before their copies.)
        let last = ["save-backups", "Save Backups", "logs", "shaders", "runtime"]
        let subs = names.filter { !$0.hasPrefix(".") && !last.contains($0) }
        for n in subs {
            let u = folder.appendingPathComponent(n)
            var dir: ObjCBool = false
            if fm.fileExists(atPath: u.path, isDirectory: &dir), dir.boolValue, let f = titleFolder(in: u, depth: depth - 1) { return f }
        }
        return nil
    }

    /// Whether two folders hold the same files (names and contents).
    static func same(_ a: URL, _ b: URL) -> Bool {
        let x = contents(a), y = contents(b)
        guard !x.isEmpty, x.count == y.count else { return false }
        return x.allSatisfy { name, url in y[name].map { FileManager.default.contentsEqual(atPath: url.path, andPath: $0.path) } ?? false }
    }

    private static func contents(_ folder: URL) -> [String: URL] {
        var d: [String: URL] = [:]
        guard let e = FileManager.default.enumerator(atPath: folder.path) else { return d }
        for case let name as String in e where e.fileAttributes?[.type] as? FileAttributeType == .typeRegular {
            d[name] = folder.appendingPathComponent(name)
        }
        return d
    }

    static func size(of folder: URL) -> Int64 {
        guard let items = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in items {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true { total += Int64(values?.fileSize ?? 0) }
        }
        return total
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return f
    }()
}

enum SaveError: LocalizedError, Equatable {
    case noSaves(String), noBackup
    var errorDescription: String? {
        switch self {
        case .noSaves(let f): "No saves of the game were found in \(f)."
        case .noBackup: "The current saves could not be backed up, so nothing was changed."
        }
    }
}
