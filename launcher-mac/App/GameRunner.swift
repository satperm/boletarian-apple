// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-FileCopyrightText: Copyright 2026 satperm
// SPDX-License-Identifier: GPL-2.0-or-later
// The programs the launcher starts: the game, the build of the native code, the shader preparation. After iss_mac_port's
// launcher/App/GameRunner.swift.
import Foundation

enum GameRunner {
    /// One copy of the game (or of a preparation) at a time, whoever started it.
    static var isGameRunning: Bool { Shell.run(["/usr/bin/pgrep", "-x", "dsport"]).status == 0 }

    static func check(_ folder: URL, layout: Layout) -> GameCheck {
        let r = Shell.run([layout.game.path, "--check-game", folder.path])
        return r.output.isEmpty ? GameCheck(problem: "The game folder could not be checked (status \(r.status)).") : GameCheck(output: r.output)
    }

    /// What this build's prepared shaders must be marked with.
    static func fingerprint(layout: Layout, environment: [String: String]) -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = layout.game
        process.arguments = ["--translation-fingerprint"]
        process.environment = environment
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// Starts a program with its output (and errors) in `log`; `line` gets each line of it, `done` its status, both on the main
    /// queue. The launcher's own end does not wait for it.
    static func start(_ program: URL, _ arguments: [String], environment: [String: String], directory: URL, log: URL,
                      line: (@MainActor @Sendable (String) -> Void)? = nil, done: @escaping @MainActor @Sendable (Int32) -> Void) throws -> Process {
        let fm = FileManager.default
        try fm.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        fm.createFile(atPath: log.path, contents: nil)
        let file = try FileHandle(forWritingTo: log)
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        guard let line else {
            // (The game writes into the file itself: nothing of its output passes through the launcher.)
            process.standardOutput = file
            process.standardError = file
            process.terminationHandler = { p in
                let status = p.terminationReason == .uncaughtSignal ? 128 + p.terminationStatus : p.terminationStatus
                Task { @MainActor in done(status) }
            }
            try process.run()
            try? file.close()
            return process
        }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        Thread.detachNewThread {
            var rest = Data()
            while true {
                let d = pipe.fileHandleForReading.availableData
                if d.isEmpty { break }
                try? file.write(contentsOf: d)
                rest.append(d)
                while let nl = rest.firstIndex(of: 10) {
                    let text = String(decoding: rest[rest.startIndex..<nl], as: UTF8.self)
                    rest = Data(rest[rest.index(after: nl)...])
                    Task { @MainActor in line(text) }
                }
            }
            process.waitUntilExit()
            try? file.close()
            let status = process.terminationReason == .uncaughtSignal ? 128 + process.terminationStatus : process.terminationStatus
            Task { @MainActor in done(status) }
        }
        return process
    }
}
