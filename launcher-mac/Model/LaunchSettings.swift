// SPDX-License-Identifier: GPL-2.0-or-later
// The launcher's settings: launcher.conf, "NAME=value" lines, and the environment they give the game.
// After iss_mac_port's launcher/Model/LaunchSettings.swift.
import Foundation

enum Picture: String, CaseIterable, Identifiable {
    case native, metalfx
    var id: String { rawValue }
    var label: String { self == .native ? "Native 1080p" : "MetalFX" }
}

enum FrameCap: String, CaseIterable, Identifiable {
    case game = "60", thirty = "30"
    var id: String { rawValue }
    var label: String { self == .game ? "60 (the game's)" : "30" }
}

struct LaunchSettings: Equatable {
    var gameDir: URL?
    var fullscreen = true
    var picture = Picture.native
    /// MetalFX: the drawn height and width in % of the output's, in steps of 5.
    var scale = Self.defaultScale
    static let scales = 50...100, scaleStep = 5, defaultScale = 70
    static let output = (width: 1920, height: 1080)
    /// The drawn size: every step of 5 % of 1920x1080 is whole and even.
    var drawn: (width: Int, height: Int) { picture == .native ? Self.output : (Self.output.width * scale / 100, Self.output.height * scale / 100) }
    static func step(_ v: Int) -> Int { min(scales.upperBound, max(scales.lowerBound, (v + scaleStep / 2) / scaleStep * scaleStep)) }
    var frameInterpolation = false
    var cap = FrameCap.game
    var metalHUD = false
    var vibration = true
    var waveHaptics = false
    var backUpSaves = true
    var showLauncher = true
    var lookForUpdates = true
    /// Lines the launcher does not know, kept as they are; those that begin with DS_, VKM_ or MTL_ go to the game's
    /// environment (a diagnosis asked for in an issue).
    var others: [String] = []

    static let passed = ["DS_", "VKM_", "MTL_"]

    init() {}

    init(text: String) {
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, line != Self.header else { continue }
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { others.append(line); continue }
            let name = line[..<eq].trimmingCharacters(in: .whitespaces), value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            let on = value == "1"
            switch name {
            case "GAME": gameDir = value.isEmpty ? nil : URL(fileURLWithPath: value)
            case "FULLSCREEN": fullscreen = on
            case "PICTURE": picture = Picture(rawValue: value) ?? .native
            case "METALFX_SCALE": scale = Int(value).map(Self.step) ?? Self.defaultScale
            case "FRAME_INTERPOLATION": frameInterpolation = on
            case "FRAME_CAP": cap = FrameCap(rawValue: value) ?? .game
            case "METAL_HUD": metalHUD = on
            case "VIBRATION": vibration = on
            case "WAVE_HAPTICS": waveHaptics = on
            case "BACK_UP_SAVES": backUpSaves = on
            case "SHOW_LAUNCHER": showLauncher = on
            case "LOOK_FOR_UPDATES": lookForUpdates = on
            default: others.append(line)
            }
        }
    }

    init(contentsOf url: URL) { self.init(text: (try? String(contentsOf: url, encoding: .utf8)) ?? "") }

    static let header = "# Boletarian Apple's launcher. Lines that begin with DS_, VKM_ or MTL_ go to the game as they are."

    var text: String {
        func b(_ v: Bool) -> String { v ? "1" : "0" }
        return ([Self.header, "GAME=\(gameDir?.path ?? "")", "FULLSCREEN=\(b(fullscreen))", "PICTURE=\(picture.rawValue)", "METALFX_SCALE=\(scale)",
                 "FRAME_INTERPOLATION=\(b(frameInterpolation))", "FRAME_CAP=\(cap.rawValue)", "METAL_HUD=\(b(metalHUD))",
                 "VIBRATION=\(b(vibration))", "WAVE_HAPTICS=\(b(waveHaptics))", "BACK_UP_SAVES=\(b(backUpSaves))",
                 "SHOW_LAUNCHER=\(b(showLauncher))", "LOOK_FOR_UPDATES=\(b(lookForUpdates))"] + others).joined(separator: "\n") + "\n"
    }

    func write(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// What every run of the game's program needs: its home, the game, the native code.
    static func base(layout: Layout, home: URL, game: URL) -> [String: String] {
        ["DSPORT_HOME": home.path, "DS_GAME": game.path, "DS_LIFTED": layout.library.path,
         "DS_DISPLAY_MODE": "3", "VKM_ARCHIVE_MIB": "14000",
         "DS_GAME_ARGS": "+physicsMaxUpdateStepsPerFrame=6;+texturePoolLowMemoryLimitMiBs=600;+cp11_networking_skipNetworkCheckStep=1"]
    }

    /// The settings as the game reads them.
    var environment: [String: String] {
        var e = ["DS_FULLSCREEN": fullscreen ? "1" : "0"]
        switch picture {
        case .native:
            e["DS_RENDER_SIZE"] = "1920x1080"; e["DS_UPSCALER"] = "off"
        case .metalfx:
            e["DS_RENDER_SIZE"] = "\(drawn.width)x\(drawn.height)"; e["DS_UPSCALE_OUT"] = "\(Self.output.width)x\(Self.output.height)"; e["DS_UPSCALER"] = "fsr"; e["DS_MFX"] = "1"
        }
        if frameInterpolation { e["DS_FRAMEGEN"] = "1" }
        if cap == .thirty { e["DS_FRAME_CAP"] = "30" }
        if metalHUD { e["MTL_HUD_ENABLED"] = "1" }
        if !vibration { e["DS_RUMBLE"] = "0" } else if waveHaptics { e["DS_HAPTICS"] = "wave" }
        for line in others where Self.passed.contains(where: line.hasPrefix) {
            if let eq = line.firstIndex(of: "=") { e[String(line[..<eq])] = String(line[line.index(after: eq)...]) }
        }
        return e
    }

    /// For reports: without the game's folder.
    var summary: [String] {
        var s = [picture == .native ? "native 1920x1080" : "MetalFX \(scale)%, \(drawn.width)x\(drawn.height) to 1920x1080"]
        s.append("frame interpolation " + (frameInterpolation ? "on" : "off"))
        if cap == .thirty { s.append("30 FPS at most") }
        s.append(fullscreen ? "full screen" : "window")
        if metalHUD { s.append("Metal HUD") }
        s += others.filter { line in Self.passed.contains(where: line.hasPrefix) }
        return s
    }
}
