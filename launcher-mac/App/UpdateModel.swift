// SPDX-License-Identifier: GPL-2.0-or-later
// The updates' state for the window: asked once a day (unless turned off) and by "Check for Updates…"; a new version is
// offered, and put in place when the player says so.
import AppKit
import SwiftUI

@MainActor
final class UpdateModel: ObservableObject {
    enum State: Equatable {
        case idle, checking, upToDate, available(AppUpdate), downloading(Double), installing, failed(String)
    }
    @Published private(set) var state = State.idle
    @Published var showing = false
    @Published private(set) var update: AppUpdate?

    let current: String
    let bundle: URL
    private var task: Task<Void, Never>?
    private let lastKey = "UpdatesLastChecked"

    init(current: String, bundle: URL) {
        self.current = current
        self.bundle = bundle
    }

    /// At the window's opening: quietly, a failure says nothing.
    func checkQuietly(enabled: Bool) {
        guard enabled, AppVersion(current) != nil, state == .idle, Updater.due(last: UserDefaults.standard.object(forKey: lastKey) as? Date) else { return }
        check(quiet: true)
    }

    func check(quiet: Bool = false) {
        if !quiet { showing = true }
        switch state {
        case .checking, .downloading, .installing: return
        default: break
        }
        guard let v = AppVersion(current) else { state = .failed("This is a development build: it has no version to compare."); return }
        state = .checking
        task = Task {
            do {
                let u = try await Updater.check(after: v)
                UserDefaults.standard.set(Date(), forKey: lastKey)
                update = u
                state = u.map(State.available) ?? .upToDate
            } catch {
                state = quiet && !showing ? .idle : .failed(error.localizedDescription)
            }
        }
    }

    func install() {
        guard let u = update else { return }
        if let why = Updater.obstacle(bundle: bundle) { state = .failed(why); return }
        state = .downloading(0)
        task = Task {
            do {
                // (On the app's own volume, so that the change of places is one step.)
                let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: bundle, create: true)
                defer { try? FileManager.default.removeItem(at: folder) }
                let zip = folder.appendingPathComponent("app.zip")
                try await download(u, to: zip)
                state = .installing
                let bundle = bundle
                try await Task.detached {
                    try Updater.replace(bundle, with: Updater.unpack(zip, update: u, into: folder))
                    try Updater.reopen(bundle)
                }.value
                // (AppKit refuses to quit while a sheet is open.)
                showing = false
                for _ in 0..<30 where NSApp.windows.contains(where: { $0.attachedSheet != nil }) { try? await Task.sleep(for: .milliseconds(100)) }
                NSApp.terminate(nil)
            } catch is CancellationError {
                state = .available(u)
            } catch let e as URLError where e.code == .cancelled {
                state = .available(u)
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() { task?.cancel() }

    private func download(_ u: AppUpdate, to file: URL) async throws {
        let watch = DownloadWatch { [weak self] f in
            Task { @MainActor in if case .downloading = self?.state { self?.state = .downloading(f) } }
        }
        let (tmp, response) = try await Updater.session().download(from: u.zip, delegate: watch)
        if let h = response as? HTTPURLResponse, h.statusCode != 200 { throw UpdateError("The download failed (status \(h.statusCode)).") }
        try FileManager.default.moveItem(at: tmp, to: file)
    }
}

private final class DownloadWatch: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private var seen: NSKeyValueObservation?
    private let tell: @Sendable (Double) -> Void
    init(_ tell: @escaping @Sendable (Double) -> Void) { self.tell = tell }
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        seen = task.progress.observe(\.fractionCompleted) { [tell] p, _ in tell(p.fractionCompleted) }
    }
}

struct UpdateView: View {
    @ObservedObject var model: UpdateModel
    let busy: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(.system(size: 28)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.title3.bold())
                    Text("You have \(model.current).").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
            }
            content
            HStack {
                Button("All Releases") { NSWorkspace.shared.open(Updater.page) }
                Spacer()
                buttons
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private var title: String {
        switch model.state {
        case .idle, .checking: "Looking for updates…"
        case .upToDate: "\(Layout.name) is up to date"
        case .available(let u): "Version \(u.version) is available"
        case .downloading: "Downloading…"
        case .installing: "Installing…"
        case .failed: "The update did not work"
        }
    }
    private var symbol: String {
        switch model.state {
        case .upToDate: "checkmark.seal.fill"
        case .failed: "exclamationmark.triangle.fill"
        default: "arrow.down.circle.fill"
        }
    }

    /// The release's notes: headings and lists by hand, the rest as Markdown's own inline marks.
    private func notes(_ text: String) -> AttributedString {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let l = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if l.hasPrefix("#") { return "**" + l.drop { $0 == "#" || $0 == " " } + "**" }
            return l.hasPrefix("- ") ? "• " + l.dropFirst(2) : l
        }.joined(separator: "\n")
        return (try? AttributedString(markdown: lines, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .available(let u):
            ScrollView {
                Text(notes(u.notes))
                    .font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 200)
            Text(busy ? "Quit the game first." : "\(u.size / 1_000_000) MB. The app restarts by itself; saves and settings stay. When the version changes the game's code or shaders, the next Play makes them again.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        case .downloading(let f): ProgressView(value: f)
        case .checking, .installing, .idle: ProgressView().controlSize(.small)
        case .failed(let why): Text(why).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        case .upToDate: EmptyView()
        }
    }

    @ViewBuilder private var buttons: some View {
        switch model.state {
        case .available:
            Button("Later") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Update") { model.install() }.keyboardShortcut(.defaultAction).disabled(busy)
        case .downloading: Button("Cancel") { model.cancel() }
        case .installing: EmptyView()
        case .failed:
            Button("Try Again") { model.update == nil ? model.check() : model.install() }.disabled(busy)
            Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
        default: Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
        }
    }
}
