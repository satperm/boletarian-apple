// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-FileCopyrightText: Copyright 2026 satperm
// SPDX-License-Identifier: GPL-2.0-or-later
// Which keys and mouse buttons press what on the pad (controls.txt). After iss_mac_port's launcher/App/ControlsView.swift.
import AppKit
import SwiftUI

struct ControlsView: View {
    @ObservedObject var model: LauncherModel
    @Environment(\.dismiss) private var dismiss
    @State private var controls = Controls()
    @State private var capturing: Capture?
    @State private var message: String?

    struct Capture: Identifiable {
        let target: PadTarget
        let old: String?
        var id: String { "\(target.key)/\(old ?? "")" }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Controls").font(.title2.bold())
            Text("Controllers work as they are: the game shows PlayStation or Xbox buttons by the one you hold. This is the keyboard and the mouse. Click a key to change it, then press the new one.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if model.running { Text("The game is running: changes apply the next time it starts.").font(.caption).foregroundStyle(.orange) }
            ScrollView {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    ForEach(Controls.targets) { t in row(t) }
                }
                .padding(.trailing, 8)
            }
            if let message { Text(message).font(.caption).foregroundStyle(.red) }
            HStack {
                Button("Reset All") { controls.reset(); write() }.disabled(controls.isDefault)
                Button("Show controls.txt") {
                    write()
                    NSWorkspace.shared.activateFileViewerSelecting([model.layout.controls])
                }
                .help("The same layout as text, with the mouse's settings.")
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 660, height: 560)
        .onAppear { controls = Controls(text: try? String(contentsOf: model.layout.controls, encoding: .utf8)) }
        .sheet(item: $capturing) { c in
            CaptureSheet(target: c.target, current: c.old) { name in
                if let name { controls.bind(name, to: c.target, replacing: c.old) } else if let old = c.old { controls.unbind(old) }
                write()
                capturing = nil
            } cancel: { capturing = nil }
        }
    }

    private func write() {
        do {
            try FileManager.default.createDirectory(at: model.layout.data, withIntermediateDirectories: true)
            try controls.text.write(to: model.layout.controls, atomically: true, encoding: .utf8)
            message = nil
        } catch { message = "Not saved: \(error.localizedDescription)" }
    }

    private func row(_ t: PadTarget) -> some View {
        let names = controls[t]
        return GridRow {
            Text(t.label).frame(width: 220, alignment: .leading)
            HStack(spacing: 4) {
                ForEach(names, id: \.self) { n in
                    Button { capturing = Capture(target: t, old: n) } label: { Text(Controls.label(n)).lineLimit(1).frame(minWidth: 56) }
                        .help("\(n): click to change")
                }
                if names.count < Controls.slots {
                    Button { capturing = Capture(target: t, old: nil) } label: {
                        Text(names.isEmpty ? "None (click to set)" : "+").frame(minWidth: 12).foregroundStyle(.secondary)
                    }
                    .help("Click, then press a key or a mouse button")
                }
            }
        }
    }
}

/// Waits for one key, mouse button or wheel turn in its box; with Shift, Control or Option held it is a combination.
private struct CaptureSheet: View {
    let target: PadTarget
    let current: String?
    let done: (String?) -> Void
    let cancel: () -> Void
    @State private var message: String?
    @State private var monitor: Any?
    /// A modifier is bound by itself when it is let go with nothing pressed beside it.
    @State private var held: String?

    var body: some View {
        VStack(spacing: 14) {
            Text(target.label).font(.headline)
            CaptureArea { done($0) }
                .frame(width: 360, height: 110)
                .overlay {
                    VStack(spacing: 6) {
                        Text("Press a key, click a mouse button or turn the wheel here")
                        if let current { Text("Now: \(Controls.label(current))").foregroundStyle(.secondary) }
                        Text("⇧, ⌃ or ⌥ held with it makes a combination").font(.caption).foregroundStyle(.secondary)
                    }
                    .allowsHitTesting(false)
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary))
            if let message { Text(message).font(.caption).foregroundStyle(.orange) }
            HStack {
                Button("Clear") { done(nil) }.disabled(current == nil)
                Spacer()
                Button("Cancel", action: cancel)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { e in
                guard let name = Controls.keyCodes[e.keyCode] else {
                    if e.type == .keyDown { message = "The game can't read that key." }
                    return nil
                }
                if e.type == .keyDown {
                    held = nil
                    done(CaptureArea.modifiers(e) + name)
                } else if !e.modifierFlags.intersection([.shift, .control, .option]).isEmpty {
                    held = name
                } else if let h = held {
                    held = nil
                    done(h)
                }
                return nil
            }
        }
        .onDisappear {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

/// The box that takes mouse buttons and the wheel.
private struct CaptureArea: NSViewRepresentable {
    let bound: (String) -> Void

    static func modifiers(_ e: NSEvent) -> String {
        (e.modifierFlags.contains(.shift) ? "Shift+" : "") + (e.modifierFlags.contains(.control) ? "Ctrl+" : "") + (e.modifierFlags.contains(.option) ? "Alt+" : "")
    }

    final class View: NSView {
        var bound: (String) -> Void = { _ in }
        private var wheel = 0.0
        private func take(_ name: String, _ e: NSEvent) { bound(CaptureArea.modifiers(e) + name) }
        override func mouseDown(with e: NSEvent) { take("Mouse1", e) }
        override func rightMouseDown(with e: NSEvent) { take("Mouse2", e) }
        override func otherMouseDown(with e: NSEvent) { if (2...4).contains(e.buttonNumber) { take("Mouse\(e.buttonNumber + 1)", e) } }
        override func scrollWheel(with e: NSEvent) {
            // The physical direction, not "natural scrolling". (Shift turns a wheel's turn sideways.)
            let flip: Double = e.isDirectionInvertedFromDevice ? -1 : 1
            let d = e.scrollingDeltaY != 0 ? e.scrollingDeltaY : e.scrollingDeltaX
            wheel += flip * d / (e.hasPreciseScrollingDeltas ? 10 : 1)
            if wheel >= 1 { take("WheelUp", e) } else if wheel <= -1 { take("WheelDown", e) }
        }
    }

    func makeNSView(context: Context) -> View { let v = View(); v.bound = bound; return v }
    func updateNSView(_ view: View, context: Context) { view.bound = bound }
}
