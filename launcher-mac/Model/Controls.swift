// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-FileCopyrightText: Copyright 2026 satperm
// SPDX-License-Identifier: GPL-2.0-or-later
// The keyboard and mouse layout: controls.txt, "<input> = <pad target>" lines among comments and mouse settings (the game's
// crates/runtime/src/input.rs reads and writes it too). After iss_mac_port's launcher/Model/KeyMap.swift.
import Foundation

struct PadTarget: Identifiable, Hashable {
    /// The name controls.txt uses.
    let key: String
    let label: String
    var id: String { key }
}

struct Controls: Equatable {
    static let targets: [PadTarget] = [
        .init(key: "cross", label: "✕  Interact, confirm"), .init(key: "circle", label: "○  Dash, roll, back"),
        .init(key: "square", label: "□  Use item"), .init(key: "triangle", label: "△  Two-hand the weapon"),
        .init(key: "r1", label: "R1  Attack"), .init(key: "r2", label: "R2  Strong attack"),
        .init(key: "l1", label: "L1  Guard"), .init(key: "l2", label: "L2  Parry"),
        .init(key: "l3", label: "L3"), .init(key: "r3", label: "R3  Lock on"),
        .init(key: "options", label: "Options  Menu"), .init(key: "touchpad", label: "Touch pad, left half"),
        .init(key: "touchpad_r", label: "Touch pad, right half"),
        .init(key: "up", label: "D-pad up  Switch spell"), .init(key: "down", label: "D-pad down  Switch item"),
        .init(key: "left", label: "D-pad left  Left weapon"), .init(key: "right", label: "D-pad right  Right weapon"),
        .init(key: "ls_up", label: "Move forward"), .init(key: "ls_down", label: "Move back"),
        .init(key: "ls_left", label: "Move left"), .init(key: "ls_right", label: "Move right"), .init(key: "walk", label: "Walk (hold)"),
        .init(key: "rs_up", label: "Camera up"), .init(key: "rs_down", label: "Camera down"),
        .init(key: "rs_left", label: "Camera left"), .init(key: "rs_right", label: "Camera right"),
    ]
    static let slots = 3

    /// The game's own defaults (input.rs, DEFAULT_LAYOUT).
    static let defaults: [(String, String)] = [
        ("W", "ls_up"), ("S", "ls_down"), ("A", "ls_left"), ("D", "ls_right"), ("LAlt", "walk"), ("Space", "circle"), ("Mouse1", "r1"),
        ("Shift+Mouse1", "r2"), ("Mouse2", "l1"), ("LCtrl", "l2"), ("F", "triangle"), ("R", "square"), ("E", "cross"), ("Q", "r3"), ("Mouse3", "r3"),
        ("G", "touchpad"), ("Esc", "options"), ("Up", "up"), ("Down", "down"), ("Right", "right"), ("Left", "left"), ("WheelUp", "up"),
        ("WheelDown", "down"), ("Shift+WheelUp", "right"), ("Shift+WheelDown", "left"), ("Shift+Left", "l1"), ("Shift+Right", "r1"),
        ("Enter", "cross"), ("Backspace", "circle"), ("I", "rs_up"), ("K", "rs_down"), ("J", "rs_left"), ("L", "rs_right"),
    ]

    private struct Line: Equatable { var input: String, target: String, comment: String }
    /// The bindings in the file's order, and the lines before them (comments, mouse settings) and among them (a pad's buttons).
    private var lines: [Line]
    private var head: [String]

    static let settings = ["mouse_look", "mouse_look_raw", "mouse_sensitivity", "mouse_sensitivity_y", "mouse_invert_y"]

    init() {
        head = ["# Keyboard and mouse layout. The game's menu (Key Bindings) and the launcher write it; delete it to get the defaults back.", "",
                "mouse_look = 1", "mouse_look_raw = 1", "mouse_sensitivity = 1.0", "mouse_invert_y = 0", ""]
        lines = Self.defaults.map { Line(input: $0.0, target: $0.1, comment: "") }
    }

    /// nil or no binding in it: the defaults.
    init(text: String?) {
        self.init()
        guard let text else { return }
        var head: [String] = [], lines: [Line] = []
        for raw in text.components(separatedBy: "\n") {
            let hash = raw.firstIndex(of: "#")
            let code = raw[..<(hash ?? raw.endIndex)]
            let p = code.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if p.count == 2, let t = Self.targets.first(where: { $0.key == p[1].lowercased() }), let name = Self.canonical(p[0]) {
                lines.append(Line(input: name, target: t.key, comment: hash.map { String(raw[$0...]) } ?? ""))
            } else if !(lines.isEmpty && raw.isEmpty && head.last == "") {
                head.append(raw)
            }
        }
        while head.last == "" { head.removeLast() }
        guard !lines.isEmpty else { return }
        self.head = head + [""]
        self.lines = lines
    }

    var text: String {
        (head + lines.map { l in
            let s = "\(l.input) = \(l.target)"
            return l.comment.isEmpty ? s : s.padding(toLength: max(24, s.count + 1), withPad: " ", startingAt: 0) + l.comment
        }).joined(separator: "\n") + "\n"
    }

    subscript(target: PadTarget) -> [String] { lines.filter { $0.target == target.key }.map(\.input) }

    /// `input` presses `target`, in the place of `old` when one is given; whatever it pressed before it presses no more.
    mutating func bind(_ input: String, to target: PadTarget, replacing old: String? = nil) {
        lines.removeAll { $0.input == input && !($0.target == target.key && $0.input == old) }
        if let old, let i = lines.firstIndex(where: { $0.input == old && $0.target == target.key }) {
            lines[i] = Line(input: input, target: target.key, comment: "")
        } else {
            lines.append(Line(input: input, target: target.key, comment: ""))
        }
    }

    mutating func unbind(_ input: String) { lines.removeAll { $0.input == input } }

    var isDefault: Bool {
        Set(lines.map { "\($0.input)=\($0.target)" }) == Set(Self.defaults.map { "\($0.0)=\($0.1)" })
    }

    /// The defaults' bindings, the mouse settings and comments as they are.
    mutating func reset() { lines = Self.defaults.map { Line(input: $0.0, target: $0.1, comment: "") } }

    /// The names controls.txt takes, as they are written there.
    static let names: [String] = (65...90).map { String(UnicodeScalar($0)) } + (0...9).map(String.init) + (2...12).map { "F\($0)" }
        + ["Space", "Enter", "Esc", "Tab", "Backspace", "Up", "Down", "Left", "Right", "Shift", "LShift", "RShift", "Ctrl", "LCtrl", "RCtrl", "Alt",
           "LAlt", "RAlt", "CapsLock", "Insert", "Delete", "Home", "End", "PageUp", "PageDown", "Mouse1", "Mouse2", "Mouse3", "Mouse4", "Mouse5",
           "WheelUp", "WheelDown"]
    static let modifiers = ["Shift+", "Ctrl+", "Alt+"]

    static func canonical(_ input: String) -> String? {
        var rest = Substring(input.filter { $0 != " " }), mods = ""
        while let m = modifiers.first(where: { rest.lowercased().hasPrefix($0.lowercased()) }) {
            mods += m
            rest = rest.dropFirst(m.count)
        }
        return names.first { $0.caseInsensitiveCompare(rest) == .orderedSame }.map { mods + $0 }
    }

    /// The Mac's key codes (NSEvent.keyCode) of the keys the game can read.
    static let keyCodes: [UInt16: String] = [
        0x00: "A", 0x0B: "B", 0x08: "C", 0x02: "D", 0x0E: "E", 0x03: "F", 0x05: "G", 0x04: "H", 0x22: "I", 0x26: "J", 0x28: "K", 0x25: "L", 0x2E: "M",
        0x2D: "N", 0x1F: "O", 0x23: "P", 0x0C: "Q", 0x0F: "R", 0x01: "S", 0x11: "T", 0x20: "U", 0x09: "V", 0x0D: "W", 0x07: "X", 0x10: "Y", 0x06: "Z",
        0x12: "1", 0x13: "2", 0x14: "3", 0x15: "4", 0x17: "5", 0x16: "6", 0x1A: "7", 0x1C: "8", 0x19: "9", 0x1D: "0", 0x24: "Enter", 0x4C: "Enter",
        0x35: "Esc", 0x33: "Backspace", 0x30: "Tab", 0x31: "Space", 0x39: "CapsLock", 0x78: "F2", 0x63: "F3", 0x76: "F4", 0x60: "F5", 0x61: "F6",
        0x62: "F7", 0x64: "F8", 0x65: "F9", 0x6D: "F10", 0x67: "F11", 0x6F: "F12", 0x72: "Insert", 0x73: "Home", 0x74: "PageUp", 0x75: "Delete",
        0x77: "End", 0x79: "PageDown", 0x7C: "Right", 0x7B: "Left", 0x7D: "Down", 0x7E: "Up", 0x3B: "LCtrl", 0x38: "LShift", 0x3A: "LAlt",
        0x3E: "RCtrl", 0x3C: "RShift", 0x3D: "RAlt",
    ]

    /// What the window shows for a name.
    static func label(_ input: String) -> String {
        let shown = ["Mouse1": "Left click", "Mouse2": "Right click", "Mouse3": "Middle click", "Mouse4": "Mouse 4", "Mouse5": "Mouse 5",
                     "WheelUp": "Wheel ↑", "WheelDown": "Wheel ↓", "Up": "↑", "Down": "↓", "Left": "←", "Right": "→", "LShift": "⇧ left",
                     "RShift": "⇧ right", "Shift": "⇧", "LCtrl": "⌃ left", "RCtrl": "⌃ right", "Ctrl": "⌃", "LAlt": "⌥ left", "RAlt": "⌥ right", "Alt": "⌥"]
        var rest = Substring(input), mods = ""
        for (m, s) in [("Shift+", "⇧"), ("Ctrl+", "⌃"), ("Alt+", "⌥")] where rest.hasPrefix(m) { mods += s; rest = rest.dropFirst(m.count) }
        return (mods.isEmpty ? "" : mods + " ") + (shown[String(rest)] ?? String(rest))
    }
}
