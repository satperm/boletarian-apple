// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-FileCopyrightText: Copyright 2026 satperm
// SPDX-License-Identifier: GPL-2.0-or-later
// The launcher's window: two pages of two columns, Play at the bottom, as iss_mac_port's launcher/App/LauncherView.swift.
import AppKit
import SwiftUI

struct LauncherView: View {
    /// Whether a display here can show more than white.
    static let size = CGSize(width: 940, height: 724)

    @ObservedObject var model: LauncherModel
    @ObservedObject private var updates: UpdateModel
    @StateObject private var art = GameArt()

    enum Page: Hashable { case general, graphics }
    @State private var page: Page

    init(model: LauncherModel, page: Page = .general) {
        self.model = model
        updates = model.updates
        _page = State(initialValue: page)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Group {
                switch page {
                case .general: general
                case .graphics: graphics
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .disabled(model.busy)
            .onChange(of: model.settings) { model.save() }
            statusRow
            GoldRule().padding(.horizontal, 20).padding(.top, 10)
            footer
        }
        .frame(width: LauncherView.size.width, height: LauncherView.size.height)
        .background { Backdrop(image: art.backdrop) }
        .soulsLook()
        .onAppear { art.load(model.settings.gameDir) }
        .onChange(of: model.settings.gameDir) { art.load(model.settings.gameDir) }
        .sheet(isPresented: $model.showingCrashReport) {
            if let report = model.crashReport { CrashReportView(report: report, model: model).soulsSheet() }
        }
        // (A second .sheet on the same view would never show: SwiftUI presents one per view.)
        .background { Color.clear.sheet(isPresented: $model.showingSaves) { SavesView(model: model).soulsSheet() } }
        .background { Color.clear.sheet(isPresented: $model.showingControls) { ControlsView(model: model).soulsSheet() } }
        .background { Color.clear.sheet(isPresented: $model.showingProblem) { ProblemView(model: model).soulsSheet() } }
        .background { Color.clear.sheet(isPresented: $updates.showing) { UpdateView(model: updates, busy: model.busy).soulsSheet() } }
        .onAppear { updates.checkQuietly(enabled: model.settings.lookForUpdates) }
        .background {
            Color.clear.sheet(isPresented: Binding(get: { model.benchmarkReport != nil }, set: { if !$0 { model.benchmarkReport = nil } })) {
                if let r = model.benchmarkReport { BenchmarkView(report: r, model: model).soulsSheet() }
            }
        }
    }

    // MARK: Header: title, version, the native code's state

    private var header: some View {
        VStack(spacing: 6) {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    if let logo = art.logo {
                        Image(nsImage: logo).resizable().interpolation(.high).scaledToFit().frame(height: 84)
                            .shadow(color: .black.opacity(0.8), radius: 8, y: 2)
                            .accessibilityLabel("Demon's Souls")
                    } else {
                        HStack(spacing: 14) {
                            Image(nsImage: model.gameIcon ?? NSApp.applicationIconImage).resizable().frame(width: 68, height: 68)
                            Text("Demon's Souls").font(Souls.serif(32))
                        }
                        .frame(height: 84)
                    }
                    HStack(spacing: 8) {
                        Button { NSApp.sendAction(#selector(AppDelegate.showAbout(_:)), to: NSApp.delegate, from: nil) } label: {
                            Text("\(Layout.name) \(model.appVersion)").font(Souls.serif(12.5, .regular)).foregroundStyle(.white.opacity(0.85)).shadow(color: .black, radius: 3)
                        }
                        .buttonStyle(.plain).help("About \(Layout.name)")
                        if case .available(let u) = updates.state {
                            Button { updates.showing = true } label: { Label("Update to \(u.version)", systemImage: "arrow.down.circle.fill") }
                                .controlSize(.small).buttonStyle(SoulsButton(prominent: true))
                        }
                    }
                }
                Spacer()
                nativeBadge
            }
            // Not a TabView: SwiftUI loops when switching its tabs back.
            SoulsTabs(items: [(.general, "General"), (.graphics, "Graphics and Performance")], selection: $page)
        }
        .padding(.horizontal, 24)
        .padding(.top, 34)   // under the traffic lights (full-size content view)
        .padding(.bottom, 10)
    }

    @ViewBuilder private var nativeBadge: some View {
        Group {
            if let step = model.step {
                TimelineView(.periodic(from: .now, by: 5)) { t in
                    HStack(spacing: 8) {
                        if let f = step.fraction { ProgressView(value: f).frame(width: 110) } else { ProgressView().controlSize(.small) }
                        VStack(alignment: .leading, spacing: 0) {
                            Text(step.title).font(.callout.weight(.medium))
                            Text(step.line(now: t.date)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .glassCapsule(tint: Souls.gold)
                }
            } else {
                switch model.native {
                case .ready: badge("Native Apple Silicon", systemImage: "checkmark.seal.fill", tint: .green)
                case .failed: badge("The native build failed", systemImage: "exclamationmark.triangle.fill", tint: .orange)
                case .absent: badge(model.rebuild ? "Native build after the update" : "Native build at the first start", systemImage: "hammer", tint: .secondary)
                case .unknown: EmptyView()
                }
            }
        }
        .help("The game's code is translated and compiled for Apple Silicon from your own game files, on this Mac, once. The app carries no part of the game.")
    }

    private func badge(_ text: String, systemImage: String, tint: Color) -> some View {
        Label(text, systemImage: systemImage)
            .font(.callout.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .glassCapsule(tint: tint)
    }

    // MARK: Footer: tools, status, Play

    @ViewBuilder private var statusRow: some View {
        if hasStatus {
            status
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 10)
        }
    }

    private var hasStatus: Bool { model.exitMessage != nil || model.busy || model.hint != nil || (model.canPlay && model.firstStart) }

    private func working(_ title: String, _ text: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(title)
            }
            if let text { Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
    }

    @ViewBuilder private var status: some View {
        if let message = model.exitMessage {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
                Text(message).foregroundStyle(.red).lineLimit(2).textSelection(.enabled)
                if model.crashReport != nil {
                    Button("Crash Report…") { model.showingCrashReport = true }.controlSize(.small)
                } else {
                    Button("Show Logs", action: model.openLogsFolder).controlSize(.small)
                }
            }
        } else if let step = model.step {
            if model.stopping {
                working("Stopping…", nil)
            } else if step.kind == .code {
                working("Building the native game from your files, once. The Mac is busy for a few minutes.",
                        "Next come the shaders, then \(model.after). You can close other programs meanwhile: they share the memory.")
            } else {
                working("Preparing the game's shaders for this Mac, once (again after a macOS update).",
                        "With them the game plays smoothly from the first minute. After that \(model.after).")
                        .help("You can leave the Mac alone meanwhile.")
            }
        } else if model.running {
            working(model.stopping ? "Stopping…" : model.benchmarking ? "Benchmark" + (model.benchmarkPlace.map { ": \($0)" } ?? ": the game starts") : "Game running",
                    model.benchmarking && !model.stopping ? "About 7 minutes, every level. Don't touch the controls and leave the game's window in front; it closes by itself." : nil)
        } else if model.canPlay && model.firstStart {
            HStack(spacing: 8) {
                Image(systemName: "info.circle").foregroundStyle(.secondary)
                Text(model.native == .ready ? "The first Play prepares the game's shaders for this Mac: some minutes, once."
                     : model.rebuild ? "This version builds the native game anew from your files, once: some minutes. Only shaders that are missing are prepared. The benchmark is available after that."
                     : "The first Play builds the native game from your files and prepares its shaders: 15 to 30 minutes, once. The benchmark is available after that.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Do It Now", action: model.prepare).controlSize(.small).help("Build and prepare without starting the game.")
            }
        } else if let hint = model.hint {
            HStack(spacing: 8) {
                Image(systemName: hint.symbol).foregroundStyle(.orange)
                Text(hint.text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if hint.action == .battery { Button("Battery Settings…") { model.openBatterySettings() }.controlSize(.small) }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button { model.showingSaves = true } label: { Label("Saves", systemImage: "tray.full") }
                .toolButton()
            Button { model.showingControls = true } label: { Label("Controls", systemImage: "gamecontroller") }
                .toolButton()
            Button { model.openLogsFolder() } label: { Label("Logs", systemImage: "doc.text.magnifyingglass") }
                .toolButton()
            Button { model.showingProblem = true } label: { Label("Report a Problem", systemImage: "exclamationmark.bubble") }
                .toolButton()
                .help("Opens an issue on GitHub, filled in, with the session's log ready to attach.")
            Button { model.runBenchmark() } label: { Label("Benchmark", systemImage: "speedometer") }
                .toolButton()
                .disabled(!model.canBenchmark)
                .help(model.native == .ready ? "Measures this Mac with these settings at the start of every level, about 7 minutes. Your saves are not touched."
                      : "Available once the native game has been built (Play, or Do It Now).")
            Spacer()
            if model.busy {
                if model.step?.kind == .shaders && model.canSkip {
                    Button("Skip") { model.skip() }.controlSize(.large).help("Start the game now; the shaders are prepared the next time.")
                }
                Button(action: { model.stop() }) { Label("Stop", systemImage: "stop.fill").frame(minWidth: 90) }
                    .controlSize(.large)
                    .disabled(model.stopping)
                    .help(model.running ? "Close the running game. Quit to the title screen in the game first: it saves there." : "Stop; what is made so far is kept where it can be.")
            } else {
                Button(action: model.play) { Label("Play", systemImage: "play.fill").frame(minWidth: 90) }
                    .keyboardShortcut(.defaultAction)
                    .prominentButton()
                    .controlSize(.large)
                    .disabled(!model.canPlay)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: Pages

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    /// A section title with a symbol, as in System Settings.
    private func title(_ text: String, _ symbol: String) -> some View { Label(text, systemImage: symbol).font(Souls.serif(14.5)).foregroundStyle(Souls.gold) }

    /// A row label with a one-line explanation under it.
    private func label(_ text: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(text)
            Text(subtitle).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var general: some View {
        HStack(alignment: .top, spacing: 14) {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Game folder")
                            Spacer()
                            if model.checking { ProgressView().controlSize(.small) }
                            Button("Choose…", action: model.chooseGameFolder)
                        }
                        // (`~/…`: a picture of this window goes into reports, the user's name should not.)
                        let path = model.settings.gameDir.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? "Not chosen"
                        Text(path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            .lineLimit(1).truncationMode(.middle).help(path)
                        if let problem = model.gameProblem {
                            Label(problem, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(model.settings.gameDir == nil ? .orange : .red)
                                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        } else if let c = model.check {
                            Label(c.line, systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
                        }
                    }
                } header: { title("Game", "folder") } footer: {
                    caption("Your own copy of the game for the PlayStation 5, version 01.007.000, with decrypted executables. The app only reads it.")
                }
                Section {
                    Toggle(isOn: $model.settings.vibration) {
                        label("Controller vibration", "DualSense, DualShock 4 and Xbox controllers.")
                    }
                    Toggle(isOn: $model.settings.waveHaptics) {
                        label("DualSense haptics over USB (experimental)", "The game's own haptic waves instead of plain vibration. The controller must be on a cable.")
                    }
                    .disabled(!model.settings.vibration)
                } header: { title("Controller", "gamecontroller") }
            }
            .formStyle(.grouped).soulsPanel()
            Form {
                Section {
                    Picker(selection: $model.settings.fullscreen) {
                        Text("Windowed").tag(false)
                        Text("Full screen").tag(true)
                    } label: { label("Window", "Full screen turns on macOS's Game Mode.") }
                    .pickerStyle(.segmented)
                    Toggle(isOn: $model.settings.metalHUD) {
                        label("Metal HUD", "Apple's overlay: FPS, GPU time, memory.")
                    }
                } header: { title("Display", "display") }
                Section {
                    Toggle(isOn: $model.settings.backUpSaves) {
                        label("Back up the saves before every start", "The newest \(SaveStore.autoKeep) copies are kept. See Saves.")
                    }
                    Toggle(isOn: $model.settings.showLauncher) {
                        label("Show this window every time", "Off: the game starts at once. Hold \u{2325} while opening to see it.")
                    }
                    HStack {
                        Toggle(isOn: $model.settings.lookForUpdates) { label("Look for updates", "Once a day, on GitHub. Version \(model.appVersion).") }
                        Button("Check Now") { updates.check() }.controlSize(.small)
                    }
                } header: { title("Launcher", "macwindow") } footer: {
                    caption("Found a bug? Note the place and the time, then Report a Problem.")
                }
            }
            .formStyle(.grouped).soulsPanel()
        }
        .padding(.horizontal, 20)
    }

    private var graphics: some View {
        HStack(alignment: .top, spacing: 14) {
            Form {
                Section {
                    Picker(selection: $model.settings.picture) {
                        ForEach(Picture.allCases) { Text($0.label).tag($0) }
                    } label: {
                        label("Picture", model.settings.picture == .native ? "Every pixel drawn: the sharpest, the most GPU work." : "Drawn smaller and rebuilt at 1080p by Apple's MetalFX.")
                    }
                    .pickerStyle(.segmented)
                    if model.settings.picture == .metalfx {
                        LabeledContent {
                            HStack(spacing: 8) {
                                Slider(value: Binding(get: { Double(model.settings.scale) }, set: { model.settings.scale = LaunchSettings.step(Int($0.rounded())) }),
                                       in: Double(LaunchSettings.scales.lowerBound)...Double(LaunchSettings.scales.upperBound), step: Double(LaunchSettings.scaleStep))
                                    .labelsHidden().frame(width: 150).accessibilityLabel("Drawn size")
                                Text("\(model.settings.scale)%").monospacedDigit().frame(width: 42, alignment: .trailing)
                            }
                        } label: {
                            label("Drawn size", "\(model.settings.drawn.width) x \(model.settings.drawn.height)" + (model.settings.scale == 100 ? ": MetalFX smooths edges only." : "."))
                        }
                        caption("MetalFX is worth it when the graphics chip is the limit (the benchmark says so). On fast Macs it adds little.")
                    }
                } header: { title("Resolution", "arrow.up.left.and.arrow.down.right") }
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "speedometer").foregroundStyle(.secondary).font(.title3)
                        VStack(alignment: .leading, spacing: 8) {
                            Text("What does this Mac need?").font(.callout.weight(.semibold))
                            Text("The benchmark stands at the start of every level with these settings and tells whether the graphics chip, the processor or the frame cap is the limit. The report can be shared on GitHub.")
                                .font(.callout).fixedSize(horizontal: false, vertical: true)
                            HStack {
                                Button("Run (7 min)") { model.runBenchmark() }.disabled(!model.canBenchmark)
                                Button("Earlier Reports") { model.openBenchmarks() }
                            }
                            .controlSize(.small)
                            if model.native != .ready { caption("Available once the native game has been built.") }
                        }
                    }
                } header: { title("Benchmark", "gauge.with.dots.needle.67percent") }
            }
            .formStyle(.grouped).soulsPanel()
            Form {
                Section {
                    Toggle(isOn: $model.settings.frameInterpolation) {
                        label("Frame interpolation", "MetalFX makes a picture between every two: about twice the frames shown.")
                    }
                    if model.settings.frameInterpolation {
                        caption("Motion is much smoother; the controls answer about half a frame later. Best on 120 Hz displays, from about 40 drawn frames a second.")
                    }
                    Picker(selection: $model.settings.cap) {
                        ForEach(FrameCap.allCases) { Text($0.label).tag($0) }
                    } label: {
                        label("Frame rate cap", "30: about half the power, quiet fans, a longer battery.")
                    }
                    .pickerStyle(.segmented)
                } header: { title("Frame rate", "film.stack") }
                Section {
                    label("The game's own modes", "In the game: Settings, Graphics Mode. Performance is what this port is tuned for; Cinematic runs at 30 FPS.")
                } header: { title("In the game", "slider.horizontal.3") }
            }
            .formStyle(.grouped).soulsPanel()
        }
        .padding(.horizontal, 20)
    }
}

/// The benchmark's report: what limits this Mac, a row a place, and the ways to keep or share it.
struct BenchmarkView: View {
    let report: BenchmarkReport
    @ObservedObject var model: LauncherModel
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(BenchmarkReport.f1(report.run.fps)).font(.system(size: 40, weight: .bold)).monospacedDigit()
                Text("FPS on average").foregroundStyle(.secondary)
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(report.system.chip).font(.headline)
                    Text(report.settings.first ?? "").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(report.verdict).fixedSize(horizontal: false, vertical: true)
            ScrollView { Grid(alignment: .trailing, horizontalSpacing: 16, verticalSpacing: 7) {
                GridRow {
                    head("Place").gridColumnAlignment(.leading)
                    head("FPS"); head("1% low"); head("Frame p99"); head("GPU a frame"); head("GPU busy"); head("CPU cores"); head("Limit")
                }
                Divider().gridCellColumns(8)
                ForEach(Array(zip(report.run.scenes, report.limits).enumerated()), id: \.offset) { _, x in
                    let (s, l) = x
                    GridRow {
                        HStack(spacing: 10) {
                            Text(s.place).lineLimit(1).frame(width: 160, alignment: .leading)
                            ProgressView(value: min(1, s.fps / Double(report.cap))).frame(width: 90).tint(tint(s.fps))
                        }
                        Text(BenchmarkReport.f1(s.fps)).fontWeight(.semibold)
                        Text(BenchmarkReport.f1(s.low1))
                        Text(BenchmarkReport.f1(s.p99) + " ms")
                        Text(BenchmarkReport.f1(s.gpu_ms) + " ms")
                        Text(String(format: "%.0f%%", s.gpu_busy))
                        Text(BenchmarkReport.f1(s.cpu_cores))
                        Text(l == .cap ? "Cap" : l == .both ? "GPU, CPU" : l.rawValue).foregroundStyle(l == .cap ? .green : .orange)
                    }
                    .monospacedDigit()
                }
            }.padding(.trailing, 12) }
            VStack(alignment: .leading, spacing: 3) {
                ForEach(report.notes, id: \.self) { Text($0) }
                Text(report.system.line)
                if let p = report.power { Text(p.line) }
            }
            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                Button("Reports Folder") { model.openBenchmarks() }
                Spacer()
                if copied { Text("Copied").foregroundStyle(.secondary) }
                Button("Copy Report") { LauncherModel.copy(report.text); copied = true }
                Button("Share on GitHub…") { model.shareBenchmark(report) }
                    .help("Opens a new issue with the report filled in; nothing is sent until you submit it.")
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 860, height: 640)
    }

    private func head(_ t: String) -> some View { Text(t).font(.caption.bold()).foregroundStyle(.secondary) }
    private func tint(_ fps: Double) -> Color { fps >= 45 ? .green : fps >= 29 ? .yellow : .red }
}

/// The game stopped with an error: what happened, and a report for an issue.
private struct CrashReportView: View {
    let report: CrashReport
    @ObservedObject var model: LauncherModel
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("The game stopped").font(.title2.bold())
            Text(report.summary)
            ScrollView {
                Text(report.report)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            if let bundle = model.crashBundle {
                HStack(spacing: 8) {
                    Image(systemName: "doc.zipper").foregroundStyle(.secondary)
                    Text("For the issue: \(bundle.lastPathComponent)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([bundle]) }.controlSize(.small)
                }
            }
            HStack {
                Button("Show Log in Finder", action: model.showLog)
                Spacer()
                if copied { Text("Copied").foregroundStyle(.secondary) }
                Button("Copy Report") { LauncherModel.copy(report.report); copied = true }
                Button("Report on GitHub…") { model.reportCrash() }
                    .help("Opens a new issue with the report filled in; nothing is sent until you submit it.")
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 760, height: 560)
    }
}

// MARK: The parts' styles
extension View {
    func glassCapsule(tint: Color) -> some View {
        background { Capsule().fill(Souls.ink.opacity(0.72)) }.overlay { Capsule().strokeBorder(tint.opacity(0.55), lineWidth: 1) }
    }
    func toolButton() -> some View { buttonStyle(SoulsButton()) }
    func prominentButton() -> some View { buttonStyle(SoulsButton(prominent: true)) }
}
