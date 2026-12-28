// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-FileCopyrightText: Copyright 2026 satperm
// SPDX-License-Identifier: GPL-2.0-or-later
// The app's main program: the launcher window. It asks GitHub for newer releases (UpdateModel) and sends nothing else. After iss_mac_port's
// launcher/App/main.swift.
import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: LauncherModel!
    private var window: NSWindow?
    private var direct = false
    private var quitWhenDone = false
    private var quitAfterStop = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let layout = Layout(bundle: Bundle.main.bundleURL)
        guard FileManager.default.isExecutableFile(atPath: layout.game.path) else {
            let alert = NSAlert()
            alert.messageText = "This copy of the app is not whole"
            alert.informativeText = "The game's program is missing. Download the app again."
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        model = LauncherModel(layout: layout)
        model.onStarted = { [weak self] in
            guard let self else { return }
            if self.direct {
                self.window?.orderOut(nil)
                NSApp.setActivationPolicy(.accessory)
            } else {
                self.showWindow(activate: false)
            }
        }
        model.onExit = { [weak self] status in self?.gameEnded(status) }
        model.load()
        // `open "Boletarian Apple.app" --args --benchmark`: the window, then the benchmark at once (testers, scripted runs).
        let arguments = CommandLine.arguments
        if arguments.contains("--benchmark") || arguments.contains("--prepare") {
            showWindow()
            // --quit: the launcher ends with the work, its status that of the work (2: it could not begin). A script need not guess.
            quitWhenDone = arguments.contains("--quit")
            whenChecked { [weak self] in
                guard let self else { return }
                let benchmark = arguments.contains("--benchmark")
                if self.quitWhenDone && !(benchmark ? self.model.canBenchmark : self.model.canPlay) {
                    FileHandle.standardError.write(Data(("not begun: " + (self.model.gameProblem ?? "the native game or the shaders are not ready") + "\n").utf8))
                    exit(2)
                }
                benchmark ? self.model.runBenchmark() : self.model.prepare()
            }
            return
        }
        // ⌥ (Option) at open shows the window even when it is turned off.
        if !NSEvent.modifierFlags.contains(.option) && model.canSkipWindow {
            whenChecked { [weak self] in
                guard let self else { return }
                // (The first start's long work is shown, and so is a problem.)
                self.direct = self.model.canPlay && !self.model.firstStart
                if self.direct { self.model.play() } else { self.showWindow() }
            }
        } else {
            showWindow()
        }
    }

    /// Once the game folder, the native code and the shaders have been looked at.
    private func whenChecked(_ then: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            for _ in 0..<300 {
                if !model.checking && (model.shadersReady != nil || model.gameProblem != nil) { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            then()
        }
    }

    private func gameEnded(_ status: Int32) {
        if quitWhenDone { exit(status == 0 ? 0 : 1) }
        if quitAfterStop {
            NSApp.reply(toApplicationShouldTerminate: true)
            return
        }
        if direct && status == 0 {
            NSApp.terminate(nil)
            return
        }
        direct = false
        showWindow()
    }

    private func showWindow(activate: Bool = true) {
        NSApp.setActivationPolicy(.regular)
        if window == nil {
            let w = NSWindow(contentRect: NSRect(origin: .zero, size: LauncherView.size),
                             styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
            w.title = Layout.name
            // The window's own header (LauncherView) carries the title: no separate title bar strip.
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isMovableByWindowBackground = true
            // (BOLETARIAN_SHOW=graphics|saves|controls|problem|report, tests: that page or sheet at once.)
            let show = ProcessInfo.processInfo.environment["BOLETARIAN_SHOW"]
            w.contentView = NSHostingView(rootView: LauncherView(model: model, page: show == "graphics" ? .graphics : .general))
            w.isReleasedWhenClosed = false
            w.center()
            window = w
            if let show { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.showForTest(show) } }
        }
        if activate {
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate()
        } else {
            window?.orderBack(nil)
        }
    }

    private func showForTest(_ what: String) {
        switch what {
        case "saves": model.showingSaves = true
        case "controls": model.showingControls = true
        case "problem": model.showingProblem = true
        case "report": model.openNewestBenchmark()
        default: break
        }
        // (BOLETARIAN_SNAP=<png>: the front window's or sheet's picture there, drawn by itself, and the end.)
        guard let file = ProcessInfo.processInfo.environment["BOLETARIAN_SNAP"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            if let v = (self?.window?.attachedSheet ?? self?.window)?.contentView, let r = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: r)
                try? r.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
            }
            exit(0)
        }
    }

    @objc func showAbout(_ sender: Any?) {
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        let credits = NSAttributedString(
            string: "A native Apple Silicon port of the PlayStation 5 game, built on Regaliant. It carries no part of the game: you need your own copy.\nGPL-3.0. Not affiliated with Sony Interactive Entertainment, Bluepoint Games or FromSoftware.",
            attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.labelColor, .paragraphStyle: center])
        NSApp.orderFrontStandardAboutPanel(options: [.applicationName: Layout.name, .applicationVersion: model?.appVersion ?? "", .version: "",
                                                     .applicationIcon: model?.gameIcon ?? NSApp.applicationIconImage as Any, .credits: credits])
        NSApp.activate()
    }

    @objc func reportProblem(_ sender: Any?) {
        guard model != nil else { return }
        showWindow()
        model.showingProblem = true
    }

    @objc func checkForUpdates(_ sender: Any?) {
        guard model != nil else { return }
        direct = false
        showWindow()
        model.updates.check()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        direct = false
        showWindow()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Quitting the launcher ends what it has started.
        guard model != nil && model.busy else { return .terminateNow }
        model.stop()
        quitAfterStop = true
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { model == nil || !model.busy }

    func applicationWillTerminate(_ notification: Notification) { if model != nil && !model.busy { model.save() } }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    let menu = NSMenu()
    let appItem = NSMenuItem()
    menu.addItem(appItem)
    let appMenu = NSMenu()
    appMenu.addItem(withTitle: "About \(Layout.name)", action: #selector(AppDelegate.showAbout(_:)), keyEquivalent: "").target = delegate
    appMenu.addItem(withTitle: "Check for Updates…", action: #selector(AppDelegate.checkForUpdates(_:)), keyEquivalent: "").target = delegate
    appMenu.addItem(withTitle: "Report a Problem…", action: #selector(AppDelegate.reportProblem(_:)), keyEquivalent: "").target = delegate
    appMenu.addItem(.separator())
    appMenu.addItem(withTitle: "Hide \(Layout.name)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    appMenu.addItem(.separator())
    appMenu.addItem(withTitle: "Quit \(Layout.name)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appItem.submenu = appMenu
    let editItem = NSMenuItem()
    menu.addItem(editItem)
    let editMenu = NSMenu(title: "Edit")
    for (t, a, k) in [("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"), ("Paste", #selector(NSText.paste(_:)), "v"),
                      ("Select All", #selector(NSText.selectAll(_:)), "a")] {
        editMenu.addItem(withTitle: t, action: a, keyEquivalent: k)
    }
    editItem.submenu = editMenu
    app.mainMenu = menu
    app.setActivationPolicy(.regular)
    app.run()
}
