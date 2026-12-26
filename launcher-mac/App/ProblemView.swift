// SPDX-License-Identifier: GPL-2.0-or-later
// "Report a Problem…": what the player saw, the session it was in, and an issue on GitHub filled in from that.
import AppKit
import SwiftUI

struct ProblemView: View {
    @ObservedObject var model: LauncherModel
    @Environment(\.dismiss) private var dismiss
    @State private var kind = ProblemReport.Kind.picture
    @State private var text = ""
    @State private var place = ""
    @State private var session: URL?
    @State private var withBenchmark = true
    @State private var sessions: [URL] = []
    @State private var benchmark: URL?
    @State private var made: URL?
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Report a problem").font(.title2.bold())
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Kind")
                    Picker("Kind", selection: $kind) { ForEach(ProblemReport.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.labelsHidden().fixedSize()
                }
                GridRow {
                    Text("What happened")
                    TextEditor(text: $text).font(.body).frame(height: 96).padding(4)
                        .background(Color(nsColor: .textBackgroundColor)).clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
                        .accessibilityLabel("What happened")
                }
                GridRow {
                    Text("Where, when")
                    TextField("Where", text: $place, prompt: Text("e.g. 1-1, the hall with the chandeliers, 20:03")).labelsHidden()
                }
                GridRow {
                    Text("Session")
                    Picker("Session", selection: $session) {
                        ForEach(sessions, id: \.self) { Text(Self.name($0, model.layout)).tag(Optional($0)) }
                        Text("No log").tag(URL?.none)
                    }.labelsHidden().fixedSize()
                }
                if benchmark != nil {
                    GridRow { Text("Benchmark"); Toggle("Attach the newest report", isOn: $withBenchmark) }
                }
            }
            Group {
                if let error { Text(error).foregroundStyle(.red) } else if let made {
                    Label("\(made.lastPathComponent) is on the clipboard and shown in Finder: drag it into the issue (or press ⌘V there), then submit.", systemImage: "paperclip")
                } else {
                    Text("Opens a new issue in your browser, filled in, and makes a zip with the session's log for it. Your user name is taken out. Nothing is sent until you submit the issue; issues are public.")
                }
            }
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if let made { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([made]) } }
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(made == nil ? "Continue on GitHub…" : "Open Again…", action: go).keyboardShortcut(.defaultAction)
                    .disabled(working || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 620)
        .onAppear {
            sessions = model.layout.sessions()
            session = sessions.first
            benchmark = model.layout.newestBenchmark()
        }
    }

    private static func name(_ u: URL, _ layout: Layout) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"; f.timeZone = TimeZone(identifier: "UTC"); f.locale = Locale(identifier: "en_US_POSIX")
        let when = f.date(from: u.lastPathComponent)?.formatted(date: .abbreviated, time: .shortened) ?? u.lastPathComponent
        return u.path.hasPrefix(layout.benchmarkHome.path) ? when + " (benchmark)" : when
    }

    private func go() {
        working = true; error = nil
        var r = ProblemReport(system: .current(appVersion: model.appVersion), settings: model.settings.summary)
        r.kind = kind; r.place = place.trimmingCharacters(in: .whitespacesAndNewlines); r.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        r.session = session?.lastPathComponent
        let (report, session, bench, layout) = (r, session, withBenchmark ? benchmark : nil, model.layout)
        Task {
            do {
                let (zip, url) = try await Task.detached {
                    var r = report
                    if let session, let d = try? Data(contentsOf: session.appendingPathComponent("dsport.log")) { r.log = String(decoding: d.suffix(400_000), as: UTF8.self) }
                    if let bench { r.benchmark = try? String(contentsOf: bench.appendingPathComponent("report.txt"), encoding: .utf8) }
                    let f = DateFormatter()
                    f.dateFormat = "yyyyMMdd-HHmmss"; f.locale = Locale(identifier: "en_US_POSIX")
                    let name = "problem-" + f.string(from: Date())
                    let files = (session.map { s in ["dsport.log", "crash.txt"].map(s.appendingPathComponent) } ?? []) + [layout.settings]
                        + (bench.map { b in ["report.txt", "report.json"].map(b.appendingPathComponent) } ?? [])
                    let zip = try ReportBundle.write(name: name, texts: ["report.md": "# \(r.title)\n\n" + r.body(attachment: nil)], copies: files, layout: layout)
                    return (zip, r.issue(attachment: zip.lastPathComponent))
                }.value
                made = zip
                LauncherModel.hand(zip, to: url)
            } catch { self.error = "The report could not be made: \(error.localizedDescription)" }
            working = false
        }
    }
}
