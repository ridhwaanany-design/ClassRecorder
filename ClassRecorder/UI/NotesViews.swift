import SwiftUI
import WebKit
@preconcurrency import AVFoundation
import AVKit

// MARK: - Player shared by the tabs

/// One player per selected recording, so transcript lines and note timestamps can jump it.
@MainActor @Observable
final class PlayerModel {
    let player: AVPlayer
    private(set) var time: Double = 0
    @ObservationIgnored private var observer: Any?

    init(url: URL) {
        player = AVPlayer(url: url)
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.time = t.seconds.isFinite ? t.seconds : 0 }
        }
    }

    func seek(_ seconds: Double, play: Bool = true) {
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        if play { player.play() }
    }

    func stop() {
        player.pause()
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
    }
}

struct SharedPlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .floating
        v.showsFullScreenToggleButton = true
        v.allowsPictureInPicturePlayback = true
        v.player = player
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) { if v.player !== player { v.player = player } }
}

// MARK: - Transcript tab

struct TranscriptTab: View {
    @Environment(AppModel.self) private var app
    let recording: Recording
    let player: PlayerModel
    @State private var search = ""
    @State private var follow = true
    @State private var fixing = false
    @AppStorage("transcriptShowsCleaned") private var showCleaned = true

    var body: some View {
        let center = app.transcripts
        let _ = center.revision
        if let s = center.status[recording.url], s.isActive {
            WorkingView(title: "Transcribing on this Mac", label: s.label, fraction: s.fraction) { center.cancel(recording.url) }
        } else if let raw = center.transcript(for: recording.url) {
            let _ = app.notes.revision
            // After class notes are made, the cleaned-up transcript is the better read.
            let cleaned = app.notes.cleanedTranscript(for: recording.url, like: raw)
            ready(showCleaned ? (cleaned ?? raw) : raw, hasCleaned: cleaned != nil)
        } else {
            VStack(spacing: 14) {
                Image(systemName: "text.quote").font(.system(size: 34)).foregroundStyle(.secondary)
                Text("Turn this class into text").font(.title3.weight(.semibold))
                Text("ClassRecorder listens to the recording and writes down every word, with timestamps you can click. It runs entirely on this Mac.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 380)
                if case .failed(let m) = center.status[recording.url] { Text(m).font(.callout).foregroundStyle(.red).multilineTextAlignment(.center).frame(maxWidth: 380) }
                Button { center.transcribe(recording.url) } label: { Label("Transcribe", systemImage: "waveform.badge.magnifyingglass") }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(recording.audioTracks == 0)
                if recording.audioTracks == 0 { Text("This recording has no sound.").font(.caption).foregroundStyle(.secondary) }
            }
            .padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func ready(_ t: Transcript, hasCleaned: Bool) -> some View {
        let q = search.trimmingCharacters(in: .whitespaces)
        let shown = q.isEmpty ? Array(t.segments.enumerated()) : t.segments.enumerated().filter { $0.element.text.localizedCaseInsensitiveContains(q) }
        let current = t.segmentIndex(at: player.time)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        .sheet(isPresented: $fixing) { FixWordSheet(recording: recording, initial: search) }
                    TextField("Search transcript", text: $search).textFieldStyle(.plain)
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
                if hasCleaned {
                    Picker("", selection: $showCleaned) {
                        Text("Cleaned").tag(true)
                        Text("Original").tag(false)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .help("Cleaned: fixed up by Apple Intelligence while making notes. Original: exactly what speech recognition heard.")
                }
                Toggle(isOn: $follow) { Image(systemName: "text.line.first.and.arrowtriangle.forward") }
                    .toggleStyle(.button).help("Follow along while playing")
                Menu {
                    Button("Copy All Text") { copy(TranscriptFile.render(t, as: .text)) }
                    Button("Copy with Timestamps") { copy(TranscriptFile.render(t, as: .timestamps)) }
                    Divider()
                    ForEach(TranscriptFile.Format.allCases) { f in
                        Button("Export \(f.title)…") { export(t, f) }
                    }
                    Divider()
                    Button("Fix a Misheard Word…") { fixing = true }
                    Button("Transcribe Again") { app.transcripts.transcribe(recording.url) }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuIndicator(.hidden).fixedSize()
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            Text("\(t.wordCount.formatted()) words · \(Transcriber.displayName(Locale(identifier: t.language.isEmpty ? "en" : t.language)))\(q.isEmpty ? "" : " · \(shown.count) matching lines")")
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 4)
            Divider()
            if t.isEmpty {
                ContentUnavailableView("No speech found", systemImage: "waveform.slash", description: Text("The recording seems to be silent or music only."))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(shown, id: \.offset) { i, seg in
                                TranscriptLineView(segment: seg, highlighted: i == current, query: q) { player.seek(seg.start) }
                                    .id(i)
                            }
                        }
                        .padding(.vertical, 8).padding(.horizontal, 8)
                    }
                    .onChange(of: current) {
                        guard follow, q.isEmpty, let c = current, player.player.rate > 0 else { return }
                        withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(c, anchor: .center) }
                    }
                }
            }
        }
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    private func export(_ t: Transcript, _ f: TranscriptFile.Format) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(recording.title).\(f.fileExtension)"
        panel.directoryURL = recording.url.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? TranscriptFile.render(t, as: f).write(to: url, atomically: true, encoding: .utf8)
    }
}

struct TranscriptLineView: View {
    let segment: TranscriptSegment
    let highlighted: Bool
    let query: String
    let onTap: () -> Void
    @State private var hover = false

    var body: some View {
        let rtl = TextScript.isRightToLeft(segment.text)
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(NotesRenderer.clock(segment.start))
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 54, alignment: .trailing)
            Text(attributed)
                .font(rtl ? .custom("Geeza Pro", size: 18) : .body)
                .lineSpacing(rtl ? 6 : 2)
                .multilineTextAlignment(rtl ? .trailing : .leading)
                .frame(maxWidth: .infinity, alignment: rtl ? .trailing : .leading)
                .environment(\.layoutDirection, rtl ? .rightToLeft : .leftToRight)
                .textSelection(.enabled)
        }
        .padding(.vertical, 6).padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(highlighted ? Color.accentColor.opacity(0.14) : (hover ? Color.primary.opacity(0.05) : .clear)))
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onHover { hover = $0 }
        .help("Play from \(NotesRenderer.clock(segment.start))")
    }

    private var attributed: AttributedString {
        var a = AttributedString(segment.text)
        guard !query.isEmpty else { return a }
        var searchFrom = a.startIndex
        while let r = a[searchFrom...].range(of: query, options: .caseInsensitive) {
            a[r].backgroundColor = .yellow.opacity(0.45)
            searchFrom = r.upperBound
        }
        return a
    }
}

struct WorkingView: View {
    let title: String
    let label: String
    let fraction: Double?
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.large).opacity(fraction == nil ? 1 : 0)
            Text(title).font(.headline)
            if let fraction { ProgressView(value: fraction).frame(maxWidth: 300) }
            Text(label).font(.callout).foregroundStyle(.secondary).monospacedDigit()
            Button("Cancel", action: cancel).controlSize(.small)
        }
        .padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Notes tab

struct NotesTab: View {
    @Environment(AppModel.self) private var app
    let recording: Recording
    let player: PlayerModel
    @State private var exportError: String?
    @State private var exporting = false
    @State private var anchor = ShareAnchor()

    var body: some View {
        let center = app.notes
        let _ = center.revision
        let _ = app.transcripts.revision
        let hasTranscript = app.transcripts.transcript(for: recording.url) != nil
        if let s = center.status[recording.url], s.isActive {
            let fraction: Double? = { if case .working(let p) = s { return p.overall }; return nil }()
            WorkingView(title: "Writing class notes on this Mac", label: s.label, fraction: fraction) { center.cancel(recording.url) }
        } else if let ts = app.transcripts.status[recording.url], ts.isActive {
            WorkingView(title: "Transcribing first", label: ts.label, fraction: ts.fraction) { app.transcripts.cancel(recording.url) }
        } else if let n = center.notes(for: recording.url) {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(n.subject.isEmpty ? "Class notes" : n.subject).font(.headline).lineLimit(1)
                    Spacer()
                    if exporting { ProgressView().controlSize(.small) }
                    Button { exportPDF(n) } label: { Label("PDF", systemImage: "doc.richtext") }.help("Save the notes as a PDF")
                    Button { exportMarkdown(n) } label: { Label("Markdown", systemImage: "number") }.help("Save the notes as Markdown")
                    Menu {
                        Button("Share as PDF…") { sharePDF(n) }
                        Button("Share as Markdown…") { app.sharing.showPicker([NotesFile.markdownURL(for: recording.url)], from: anchor) }
                        Divider()
                        Button("Copy as Markdown") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(NotesRenderer.markdown(n), forType: .string)
                        }
                        Divider()
                        Button("Make Notes Again") { center.make(recording.url) }
                    } label: { Image(systemName: "square.and.arrow.up") }
                    .menuIndicator(.hidden).fixedSize()
                    .background(ShareAnchorView(anchor: anchor))
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                if let exportError { Text(exportError).font(.caption).foregroundStyle(.red).padding(.bottom, 4) }
                Divider()
                NotesWebView(html: NotesRenderer.html(n, interactive: true)) { player.seek($0) }
            }
        } else {
            VStack(spacing: 14) {
                Image(systemName: "sparkles.rectangle.stack").font(.system(size: 34)).foregroundStyle(.secondary)
                Text("Beautiful class notes").font(.title3.weight(.semibold))
                Text("Apple Intelligence reads the whole class, cleans up the transcript in several passes, then writes organised notes with timestamps, key points, definitions, diagrams and review questions. Everything stays on this Mac.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 420)
                if let why = center.unavailableReason {
                    Text(why).font(.callout).foregroundStyle(.orange).multilineTextAlignment(.center).frame(maxWidth: 400)
                    Button("Open Apple Intelligence Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension")!)
                    }
                } else {
                    if case .failed(let m) = center.status[recording.url] { Text(m).font(.callout).foregroundStyle(.red).multilineTextAlignment(.center).frame(maxWidth: 400) }
                    Button {
                        if hasTranscript { center.make(recording.url) } else { app.transcripts.transcribe(recording.url); app.pendingNotes.insert(recording.url) }
                    } label: { Label(hasTranscript ? "Make Class Notes" : "Transcribe and Make Notes", systemImage: "sparkles") }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(recording.audioTracks == 0)
                }
            }
            .padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func exportMarkdown(_ n: ClassNotes) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(recording.title) — Notes.md"
        panel.directoryURL = recording.url.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try NotesRenderer.markdown(n).write(to: url, atomically: true, encoding: .utf8) } catch { exportError = error.localizedDescription }
    }

    private func exportPDF(_ n: ClassNotes) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(recording.title) — Notes.pdf"
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = recording.url.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exporting = true
        exportError = nil
        Task {
            do {
                try await NotesPDF.write(n, to: url)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { exportError = "Couldn't make the PDF: \(error.localizedDescription)" }
            exporting = false
        }
    }

    private func sharePDF(_ n: ClassNotes) {
        exporting = true
        Task {
            do {
                try FileManager.default.createDirectory(at: ShareCenter.cacheFolder, withIntermediateDirectories: true)
                let url = ShareCenter.cacheFolder.appendingPathComponent("\(recording.title) — Notes.pdf")
                try await NotesPDF.write(n, to: url)
                app.sharing.showPicker([url], from: anchor)
            } catch { exportError = "Couldn't make the PDF: \(error.localizedDescription)" }
            exporting = false
        }
    }
}

/// Shows notes HTML; `seek:<seconds>` links jump the player instead of navigating.
struct NotesWebView: NSViewRepresentable {
    let html: String
    let onSeek: (Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSeek: onSeek) }

    func makeNSView(context: Context) -> WKWebView {
        let web = WKWebView()
        web.navigationDelegate = context.coordinator
        web.setValue(false, forKey: "drawsBackground")
        web.loadHTMLString(html, baseURL: nil)
        context.coordinator.loaded = html
        return web
    }

    func updateNSView(_ web: WKWebView, context: Context) {
        context.coordinator.onSeek = onSeek
        if context.coordinator.loaded != html {
            context.coordinator.loaded = html
            web.loadHTMLString(html, baseURL: nil)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var onSeek: (Double) -> Void
        var loaded = ""
        init(onSeek: @escaping (Double) -> Void) { self.onSeek = onSeek }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { return decisionHandler(.allow) }
            if url.scheme == "seek" {
                onSeek(Double(url.absoluteString.dropFirst(5)) ?? 0)
                return decisionHandler(.cancel)
            }
            if action.navigationType == .linkActivated, url.scheme == "http" || url.scheme == "https" {
                NSWorkspace.shared.open(url)
                return decisionHandler(.cancel)
            }
            decisionHandler(.allow)
        }
    }
}

// MARK: - PDF

/// Lays the notes out with WebKit and prints them to a paginated PDF (A4 or Letter, per the Mac's region).
@MainActor
final class NotesPDF: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?

    static func write(_ notes: ClassNotes, to url: URL, includeTranscript: Bool = true) async throws {
        try await NotesPDF().render(NotesRenderer.html(notes, interactive: false, includeTranscript: includeTranscript), to: url)
    }

    private func render(_ html: String, to url: URL) async throws {
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        info.topMargin = 48; info.bottomMargin = 48; info.leftMargin = 50; info.rightMargin = 50
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        let width = info.paperSize.width - info.leftMargin - info.rightMargin

        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: 1000))
        web.navigationDelegate = self
        // Printing needs the view in a window; it stays off screen.
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: width, height: 1000), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = web
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            continuation = c
            web.loadHTMLString(html, baseURL: nil)
        }
        try? FileManager.default.removeItem(at: url)
        let op = web.printOperation(with: info)
        op.showsPrintPanel = false
        op.showsProgressPanel = false
        op.view?.frame = web.bounds
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            op.runModal(for: window, delegate: self, didRun: #selector(printed(_:success:contextInfo:)), contextInfo: Unmanaged.passRetained(Box(c)).toOpaque())
        }
        window.contentView = nil
        guard FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileWriteUnknown) }
    }

    private final class Box { let c: CheckedContinuation<Void, Never>; init(_ c: CheckedContinuation<Void, Never>) { self.c = c } }

    @objc private func printed(_ op: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        guard let contextInfo else { return }
        Unmanaged<Box>.fromOpaque(contextInfo).takeRetainedValue().c.resume()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Give fonts a moment to settle before printing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.continuation?.resume()
            self?.continuation = nil
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        continuation?.resume(throwing: error)
        continuation = nil
    }
}

struct FixWordSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let recording: Recording
    var initial = ""
    @State private var heard = ""
    @State private var meant = ""
    @State private var result: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Fix a misheard word").font(.headline)
            Text("Type what the transcript says and what was really said. It's fixed here and in every future transcript.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading) {
                GridRow { Text("Transcript says"); TextField("e.g. clios", text: $heard).textFieldStyle(.roundedBorder) }
                GridRow { Text("Should be"); TextField("e.g. qiyas", text: $meant).textFieldStyle(.roundedBorder).onSubmit(save) }
            }
            if let result { Text(result).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Fix", action: save).keyboardShortcut(.defaultAction).disabled(heard.isEmpty || meant.isEmpty)
            }
        }
        .padding(20).frame(width: 420)
        .onAppear { heard = initial }
    }

    private func save() {
        WordFixes.set(heard, meant)
        let n = (try? WordFixes.rewrite(transcriptOf: recording.url)) ?? 0
        app.transcripts.reload(recording.url)
        result = "Fixed \(n) line\(n == 1 ? "" : "s")."
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { dismiss() }
    }
}
