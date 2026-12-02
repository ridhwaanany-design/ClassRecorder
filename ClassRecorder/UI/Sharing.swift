import SwiftUI
@preconcurrency import AVFoundation

/// Everything to do with sending a recording somewhere: the system share sheet, one-click
/// AirDrop / Mail / Messages, a smaller copy made on the fly, copy & paste, and drag & drop.
@MainActor @Observable
final class ShareCenter {
    enum CopyKind: String {
        case compact, audio
        var preset: ExportPreset { self == .compact ? .small720 : .audioOnly }
        var label: String { self == .compact ? "smaller copy" : "audio" }
    }

    /// Smaller copies being made, by source file.
    private(set) var preparing: [URL: (kind: CopyKind, progress: Double)] = [:]
    private(set) var lastError: String?
    @ObservationIgnored private var tasks: [URL: Task<Void, Never>] = [:]

    static var cacheFolder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClassRecorder/Share", isDirectory: true)
    }

    /// Copies made for sharing are kept a few days (a Mail draft may still need them), then removed.
    static func cleanCache(olderThan days: Double = 3) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: cacheFolder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for url in items {
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(mod) > days * 86_400 { try? fm.removeItem(at: url) }
        }
    }

    // MARK: Sending

    func showPicker(_ items: [URL], from anchor: ShareAnchor) {
        guard let view = anchor.view, !items.isEmpty else { return }
        let picker = NSSharingServicePicker(items: items)
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    func perform(_ name: NSSharingService.Name, _ items: [URL]) {
        guard let service = NSSharingService(named: name), service.canPerform(withItems: items) else {
            lastError = "That sharing option isn't available on this Mac."
            return
        }
        service.perform(withItems: items)
    }

    static func canPerform(_ name: NSSharingService.Name, _ items: [URL]) -> Bool {
        NSSharingService(named: name)?.canPerform(withItems: items) ?? false
    }

    func copyToPasteboard(_ urls: [URL]) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls as [NSURL])
    }

    // MARK: Smaller copies

    func estimate(_ kind: CopyKind, for recording: Recording) -> Int64 {
        ExportPlan.make(kind.preset, custom: CustomExport(), recording: recording).estimatedBytes
    }

    /// Makes (or reuses) a compact copy, then hands it to `then`.
    func prepareCopy(_ kind: CopyKind, of recording: Recording, then: @escaping (URL) -> Void) {
        let src = recording.url
        guard preparing[src] == nil else { return }
        let plan = ExportPlan.make(kind.preset, custom: CustomExport(), recording: recording)
        try? FileManager.default.createDirectory(at: Self.cacheFolder, withIntermediateDirectories: true)
        let dest = Self.cacheFolder.appendingPathComponent("\(recording.title) (\(plan.suffix))").appendingPathExtension(plan.fileExtension)
        // Reuse a copy made from this exact file earlier.
        if let srcMod = Self.modified(src), let destMod = Self.modified(dest), destMod > srcMod, RecorderController.size(of: dest) > 0 {
            then(dest)
            return
        }
        lastError = nil
        preparing[src] = (kind, 0)
        tasks[src] = Task { [weak self] in
            let tmp = dest.deletingLastPathComponent().appendingPathComponent(".partial-" + dest.lastPathComponent)
            try? FileManager.default.removeItem(at: tmp)
            do {
                let transcoder = MediaTranscoder()
                try await withTaskCancellationHandler {
                    try await transcoder.run(source: src, destination: tmp, options: plan.options) { p in
                        Task { @MainActor in self?.preparing[src]?.progress = p }
                    }
                } onCancel: { transcoder.cancel() }
                try Task.checkCancellation()
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tmp, to: dest)
                self?.preparing[src] = nil
                then(dest)
            } catch {
                try? FileManager.default.removeItem(at: tmp)
                self?.preparing[src] = nil
                if !(error is CancellationError) { self?.lastError = "Couldn't make the \(kind.label): \(error.localizedDescription)" }
            }
            self?.tasks[src] = nil
        }
    }

    func cancelCopy(of url: URL) {
        tasks[url]?.cancel()
        tasks[url] = nil
        preparing[url] = nil
    }

    private static func modified(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
}

/// Remembers the on-screen view a share sheet should point at.
final class ShareAnchor {
    weak var view: NSView?
}

struct ShareAnchorView: NSViewRepresentable {
    let anchor: ShareAnchor
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        anchor.view = v
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) { anchor.view = nsView }
}

/// The Share menu used in the library, the notes view and the menu bar.
struct ShareMenu: View {
    @Environment(AppModel.self) private var app
    let recording: Recording
    var compact = false
    @State private var anchor = ShareAnchor()

    var body: some View {
        let share = app.sharing
        let original = [recording.url]
        Menu {
            Button("Share…") { share.showPicker(original, from: anchor) }
            if ShareCenter.canPerform(.sendViaAirDrop, original) {
                Button { share.perform(.sendViaAirDrop, original) } label: { Label("AirDrop", systemImage: "airplayaudio") }
            }
            Button { share.perform(.composeEmail, original) } label: { Label("Mail", systemImage: "envelope") }
            if ShareCenter.canPerform(.composeMessage, original) {
                Button { share.perform(.composeMessage, original) } label: { Label("Messages", systemImage: "message") }
            }
            Divider()
            if recording.hasVideo {
                Button("Share a Smaller Copy — about \(Fmt.bytes(share.estimate(.compact, for: recording)))…") {
                    share.prepareCopy(.compact, of: recording) { url in share.showPicker([url], from: anchor) }
                }
            }
            if recording.audioTracks > 0 {
                Button("Share Audio Only — about \(Fmt.bytes(share.estimate(.audio, for: recording)))…") {
                    share.prepareCopy(.audio, of: recording) { url in share.showPicker([url], from: anchor) }
                }
            }
            let notes = NotesFile.exportables(for: recording.url)
            if !notes.isEmpty {
                Divider()
                ForEach(notes, id: \.url) { item in
                    Button("Share \(item.title)…") { share.showPicker([item.url], from: anchor) }
                }
            }
            Divider()
            Button("Copy") { share.copyToPasteboard(original) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(original) }
        } label: {
            if compact { Image(systemName: "square.and.arrow.up") } else { Label("Share", systemImage: "square.and.arrow.up") }
        }
        .menuIndicator(compact ? .hidden : .visible)
        .fixedSize()
        .background(ShareAnchorView(anchor: anchor))
        .help("Share this recording")
    }
}

/// Inline progress while a smaller copy is being made for sharing.
struct SharePreparingBar: View {
    @Environment(AppModel.self) private var app
    let recording: Recording

    var body: some View {
        if let job = app.sharing.preparing[recording.url] {
            HStack(spacing: 10) {
                ProgressView(value: job.progress).frame(maxWidth: 220)
                Text("Making a \(job.kind.label) to share… \(Int(job.progress * 100))%").font(.caption).foregroundStyle(.secondary)
                Button("Cancel") { app.sharing.cancelCopy(of: recording.url) }.controlSize(.small)
            }
        } else if let err = app.sharing.lastError {
            Text(err).font(.caption).foregroundStyle(.red)
        }
    }
}
