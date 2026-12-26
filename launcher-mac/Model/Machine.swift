// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-FileCopyrightText: Copyright 2026 satperm
// SPDX-License-Identifier: GPL-2.0-or-later
// The Mac as the reports name it, its power settings and what the launcher warns of. SystemInfo and PowerState are
// iss_mac_port's (launcher/Model/CrashReport.swift, PowerMode.swift).
import Foundation

struct SystemInfo: Equatable {
    var appVersion: String
    var model: String   // hw.model, e.g. Mac16,5
    var chip: String    // machdep.cpu.brand_string, e.g. Apple M4 Max
    var cpuCores: Int
    var gpuCores: Int?
    var memoryGB: Int
    var macOS: String   // e.g. Version 26.6 (Build 25G62)

    static func current(appVersion: String) -> SystemInfo {
        func string(_ name: String) -> String {
            var size = 0
            guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
            var bytes = [CChar](repeating: 0, count: size)
            guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return "unknown" }
            return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        var memory: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &memory, &size, nil, 0)
        return SystemInfo(appVersion: appVersion, model: string("hw.model"), chip: string("machdep.cpu.brand_string"),
                          cpuCores: ProcessInfo.processInfo.processorCount,
                          gpuCores: gpuCores(ioreg: Shell.run(["/usr/sbin/ioreg", "-rc", "AGXAccelerator", "-d1"]).output),
                          memoryGB: Int(memory >> 30), macOS: ProcessInfo.processInfo.operatingSystemVersionString)
    }

    /// `"gpu-core-count" = 30` of the GPU's entry.
    static func gpuCores(ioreg: String) -> Int? {
        guard let r = ioreg.range(of: "\"gpu-core-count\" = ") else { return nil }
        return Int(ioreg[r.upperBound...].prefix { $0.isNumber })
    }

    var line: String {
        "\(chip) (\(cpuCores) CPU\(gpuCores.map { ", \($0) GPU" } ?? "") cores), \(memoryGB) GB, \(model), macOS \(macOS.replacingOccurrences(of: "Version ", with: ""))"
    }
}

/// Short commands of macOS.
enum Shell {
    @discardableResult
    static func run(_ command: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

/// macOS's Energy Mode as `pmset -g` reports it for the power source in use.
enum EnergyMode: Equatable {
    case automatic, low, high
    /// Macs without Energy Mode: only Low Power Mode on or off.
    case lowPowerOnly(on: Bool)
}

struct PowerState: Equatable {
    var mode: EnergyMode
    var onAC: Bool

    /// Parses `pmset -g` (current settings) and `pmset -g ps` (power source) output.
    static func parse(settings: String, source: String) -> PowerState? {
        var mode: EnergyMode?
        for line in settings.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2, let value = Int(parts[1]) else { continue }
            switch parts[0] {
            case "powermode": mode = value == 2 ? .high : value == 1 ? .low : .automatic
            case "lowpowermode" where mode == nil: mode = .lowPowerOnly(on: value == 1)
            default: break
            }
        }
        guard let mode else { return nil }
        return PowerState(mode: mode, onAC: source.contains("'AC Power'"))
    }

    static func current() -> PowerState? {
        parse(settings: Shell.run(["/usr/bin/pmset", "-g"]).output, source: Shell.run(["/usr/bin/pmset", "-g", "ps"]).output)
    }

    var line: String {
        let m = switch mode {
        case .automatic: "Energy Mode automatic"
        case .low, .lowPowerOnly(on: true): "Low Power Mode on"
        case .high: "High Power"
        case .lowPowerOnly(on: false): "Low Power Mode off"
        }
        return (onAC ? "power adapter" : "battery") + ", " + m
    }
}

/// What the window warns of before a start, the most important first.
struct Hint: Equatable {
    enum Action: Equatable { case none, battery }
    var symbol: String
    var text: String
    var action = Action.none

    /// GPU memory the kernel still holds after runs that have ended ("IOGPUSubMemoryDescriptor", 64 KiB each): seen in about
    /// one run of fifty, 4 to 11 GB; only a restart of the Mac gives it back.
    static func heldMB(ioclasscount: String) -> Int {
        guard let n = ioclasscount.split(separator: "=").last.flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { return 0 }
        return n / 16
    }

    /// The share of a core macOS's own housekeeping takes (`ps -Ao pcpu=,ucomm=`): after a restart or an update it indexes for
    /// 10 to 20 minutes, and the game's sound stutters beside it.
    static func housekeeping(ps: String) -> Int {
        let names: Set<String> = ["mds", "mds_stores", "mdworker", "mdworker_shared", "siriactionsd", "photoanalysisd", "mediaanalysisd",
                                  "softwareupdated", "MobileSoftwareUpdate", "backupd", "corespotlightd", "spotlightknowledged"]
        var sum = 0.0
        for line in ps.split(separator: "\n") {
            let p = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard p.count == 2, let v = Double(p[0]) else { continue }
            let name = p[1].trimmingCharacters(in: .whitespaces)
            if names.contains(name) || name.hasPrefix("XProtect") { sum += v }
        }
        return Int(sum)
    }

    static func choose(memoryGB: Int, heldMB: Int, housekeeping: Int, power: PowerState?, freeGB: Int?, needsRoom: Bool) -> Hint? {
        if needsRoom, let freeGB, freeGB < 12 {
            return Hint(symbol: "internaldrive", text: "Only \(freeGB) GB are free on the disk. The first start needs about 12 GB for the native code and the shaders.")
        }
        if heldMB >= 4096 {
            return Hint(symbol: "memorychip", text: "macOS still holds \(heldMB / 1024) GB of graphics memory left by earlier runs. Restart the Mac before a long session.")
        }
        if let power {
            if power.mode == .low || power.mode == .lowPowerOnly(on: true) {
                return Hint(symbol: "bolt.badge.clock", text: "Low Power Mode is on: the game runs much slower. Turn it off in System Settings → Battery.", action: .battery)
            }
        }
        if housekeeping >= 60 {
            return Hint(symbol: "clock.arrow.2.circlepath", text: "macOS is busy with its own work (indexing or updating). The sound may stutter until it is done, usually 10-20 minutes after a restart.")
        }
        if memoryGB < 24 {
            return Hint(symbol: "memorychip", text: "This Mac has \(memoryGB) GB of memory. The game takes 20-25 GB: expect long pauses, or an end by macOS. Macs of 24 GB and more are supported.")
        }
        if let power, power.mode == .automatic, power.onAC {
            return Hint(symbol: "bolt.badge.clock", text: "For long sessions on a MacBook Pro choose High Power in System Settings → Battery → Energy Mode, if your Mac offers it: in Automatic macOS lowers the clocks after a few minutes of play.", action: .battery)
        }
        return nil
    }

    static func current(memoryGB: Int, data: URL, needsRoom: Bool) -> Hint? {
        let free = (try? data.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage.map { Int($0 >> 30) }
        return choose(memoryGB: memoryGB, heldMB: heldMB(ioclasscount: Shell.run(["/usr/sbin/ioclasscount", "IOGPUSubMemoryDescriptor"]).output),
                      housekeeping: housekeeping(ps: Shell.run(["/bin/ps", "-Ao", "pcpu=,ucomm="]).output),
                      power: PowerState.current(), freeGB: free, needsRoom: needsRoom)
    }
}
