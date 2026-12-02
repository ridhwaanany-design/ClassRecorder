import SwiftUI
@preconcurrency import AVFoundation

struct LibraryView: View {
    @Environment(AppModel.self) private var app
    @State private var search = ""
    @State private var renaming: Recording?
    @State private var exporting: Recording?
    @State private var trashing: Recording?
    @State private var errorText: String?

    private var filtered: [Recording] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return app.library.recordings }
        return app.library.recordings.filter {
            $0.title.localizedCaseInsensitiveContains(q) || ($0.hasTranscript && app.transcripts.match(q, in: $0.url) != nil)
        }
    }

    private var selected: Recording? {
        app.selectedRecording.flatMap { app.library.recording(at: $0) }
    }

    var body: some View {
        @Bindable var app = app
        @Bindable var library = app.library
        HSplitView {
            VStack(spacing: 0) {
                if app.library.recordings.isEmpty {
                    EmptyLibraryView()
                } else {
                    List(selection: $app.selectedRecording) {
                        ForEach(filtered) { rec in
                            RecordingRow(recording: rec, match: searchMatch(rec))
                                .tag(rec.url)
                                .contextMenu { contextMenu(rec) }
                                .onDrag { NSItemProvider(contentsOf: rec.url) ?? NSItemProvider() }
                        }
                    }
                    .listStyle(.inset)
                    .onDeleteCommand { if let s = selected { trashing = s } }
                    .onCopyCommand { selected.flatMap { NSItemProvider(contentsOf: $0.url) }.map { [$0] } ?? [] }
                }
                Divider()
                LibraryFooter()
            }
            .frame(minWidth: 320, idealWidth: 380, maxWidth: 520)

            Group {
                if let rec = selected {
                    RecordingDetailView(recording: rec,
                                        onRename: { renaming = rec },
                                        onEdit: { app.editing = rec },
                                        onExport: { exporting = rec },
                                        onTrash: { trashing = rec })
                        .id(rec.url)
                } else {
                    ContentUnavailableView("Select a recording", systemImage: "film",
                                           description: Text("Play it, see its details, or compress it to save space."))
                }
            }
            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Recordings")
        .searchable(text: $search, placement: .toolbar, prompt: "Search recordings")
        .toolbar {
            ToolbarItemGroup {
                Picker("Sort", selection: $library.sortOrder) {
                    ForEach(RecordingLibrary.SortOrder.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .help("Sort recordings")
                Button {
                    NSWorkspace.shared.open(app.settings.recordingsFolder)
                } label: { Label("Open Folder", systemImage: "folder") }
                .help("Open the recordings folder in Finder")
                Button {
                    app.library.refresh()
                } label: { Label("Refresh", systemImage: "arrow.clockwise") }
            }
        }
        .sheet(item: $renaming) { rec in
            RenameSheet(recording: rec) { newName in
                do {
                    let url = try app.library.rename(rec, to: newName)
                    app.selectedRecording = url
                } catch { errorText = error.localizedDescription }
            }
        }
        .sheet(item: $exporting) { rec in
            ExportSheet(recording: rec).environment(app)
        }
        .sheet(item: $app.editing) { rec in
            EditorView(recording: rec).environment(app)
        }
        .confirmationDialog("Move “\(trashing?.title ?? "")” to the Trash?", isPresented: Binding(get: { trashing != nil }, set: { if !$0 { trashing = nil } })) {
            Button("Move to Trash", role: .destructive) {
                if let t = trashing {
                    do {
                        try app.library.moveToTrash(t)
                        if app.selectedRecording == t.url { app.selectedRecording = nil }
                    } catch { errorText = error.localizedDescription }
                }
                trashing = nil
            }
        } message: {
            Text("You can restore it from the Trash in Finder.")
        }
        .alert("Something went wrong", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK") { errorText = nil }
        } message: { Text(errorText ?? "") }
        .onAppear {
            if app.selectedRecording == nil { app.selectedRecording = app.library.recordings.first?.url }
        }
    }

    private func searchMatch(_ rec: Recording) -> String? {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, !rec.title.localizedCaseInsensitiveContains(q), rec.hasTranscript else { return nil }
        return app.transcripts.match(q, in: rec.url)
    }

    @ViewBuilder
    private func contextMenu(_ rec: Recording) -> some View {
        Button("Open in QuickTime Player") { NSWorkspace.shared.open(rec.url) }
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([rec.url]) }
        Divider()
        Button("Rename…") { renaming = rec }
        Button("Edit — Trim, Cut, Remove Silence, Speed…") { app.editing = rec }
        Button("Compress / Export…") { exporting = rec }
        Divider()
        Button(rec.hasTranscript ? "Transcribe Again" : "Transcribe") { app.transcripts.transcribe(rec.url) }
            .disabled(rec.audioTracks == 0)
        Button(rec.hasNotes ? "Make Class Notes Again" : "Make Class Notes") {
            if rec.hasTranscript { app.notes.make(rec.url) } else { app.pendingNotes.insert(rec.url); app.transcripts.transcribe(rec.url) }
        }
        .disabled(rec.audioTracks == 0 || app.notes.unavailableReason != nil)
        Divider()
        Button("Copy") { app.sharing.copyToPasteboard([rec.url]) }
        if ShareCenter.canPerform(.sendViaAirDrop, [rec.url]) {
            Button("AirDrop…") { app.sharing.perform(.sendViaAirDrop, [rec.url]) }
        }
        Button("Mail…") { app.sharing.perform(.composeEmail, [rec.url]) }
        Divider()
        Button("Move to Trash", role: .destructive) { trashing = rec }
    }
}

struct RecordingRow: View {
    @Environment(AppModel.self) private var app
    let recording: Recording
    var match: String? = nil
    @State private var thumb: NSImage?

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.85))
                if let thumb {
                    Image(nsImage: thumb).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: recording.hasVideo ? "film" : "waveform")
                        .font(.title2).foregroundStyle(.white.opacity(0.8))
                }
            }
            .frame(width: 96, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .bottomTrailing) {
                Text(Fmt.clock(recording.duration))
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(Capsule().fill(.black.opacity(0.7)))
                    .foregroundStyle(.white)
                    .padding(3)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(recording.title).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(Fmt.listDate.string(from: recording.createdAt)).font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Text(Fmt.duration(recording.duration))
                    Text("·")
                    Text(Fmt.bytes(recording.size))
                    if let r = recording.resolutionLabel { Text("·"); Text(r) } else { Text("·"); Text("Audio") }
                }
                .font(.caption2).foregroundStyle(.secondary)
                if let match {
                    Text("“\(match)”").font(.caption2).italic().foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            VStack(spacing: 6) {
                if let s = app.transcripts.status[recording.url], s.isActive {
                    ProgressView().controlSize(.mini).help(s.label)
                } else if let s = app.notes.status[recording.url], s.isActive {
                    ProgressView().controlSize(.mini).help(s.label)
                } else {
                    if recording.hasNotes { Image(systemName: "sparkles").help("Has class notes") }
                    else if recording.hasTranscript { Image(systemName: "text.quote").help("Has a transcript") }
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .task(id: recording.url) { thumb = await app.library.thumbnail(for: recording) }
    }
}

struct LibraryFooter: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let free = DiskSpace.available(at: app.settings.recordingsFolder)
        HStack {
            Text("\(app.library.recordings.count) recordings · \(Fmt.duration(app.library.totalDuration)) · \(Fmt.bytes(app.library.totalSize))")
            Spacer()
            if let free { Text("\(Fmt.bytes(free)) free") }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

struct EmptyLibraryView: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        ContentUnavailableView {
            Label("No recordings yet", systemImage: "film.stack")
        } description: {
            Text("Recordings you make show up here.")
        } actions: {
            Button("Start a Recording") { app.section = .record }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxHeight: .infinity)
    }
}

struct RecordingDetailView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case details = "Details", transcript = "Transcript", notes = "Notes"
        var id: String { rawValue }
    }

    @Environment(AppModel.self) private var app
    let recording: Recording
    var onRename: () -> Void
    var onEdit: () -> Void
    var onExport: () -> Void
    var onTrash: () -> Void
    @State private var player: PlayerModel
    @AppStorage("libraryDetailTab") private var tab: Tab = .details

    init(recording: Recording, onRename: @escaping () -> Void, onEdit: @escaping () -> Void,
         onExport: @escaping () -> Void, onTrash: @escaping () -> Void) {
        self.recording = recording
        self.onRename = onRename
        self.onEdit = onEdit
        self.onExport = onExport
        self.onTrash = onTrash
        _player = State(initialValue: PlayerModel(url: recording.url))
    }

    var body: some View {
        VSplitView {
            ZStack {
                Color.black
                if !recording.hasVideo {
                    VStack(spacing: 10) {
                        Image(systemName: "waveform").font(.system(size: 54)).foregroundStyle(.white.opacity(0.6))
                        Text("Audio recording").foregroundStyle(.white.opacity(0.6))
                    }
                }
                SharedPlayerView(player: player.player)
            }
            .frame(minHeight: 180, idealHeight: 260)

            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(recording.title).font(.title2.weight(.semibold)).textSelection(.enabled).lineLimit(2)
                        Button(action: onRename) { Image(systemName: "pencil") }.buttonStyle(.borderless).help("Rename")
                        Spacer()
                    }
                    // Full labels when there's room; icons (with tooltips) when the panel is narrow.
                    ViewThatFits(in: .horizontal) {
                        actions(labels: true)
                        actions(labels: false)
                    }
                    SharePreparingBar(recording: recording)
                    Picker("", selection: $tab) {
                        ForEach(Tab.allCases) { t in Text(label(t)).tag(t) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 10)
                Divider()
                switch tab {
                case .details: details
                case .transcript: TranscriptTab(recording: recording, player: player)
                case .notes: NotesTab(recording: recording, player: player)
                }
            }
            .frame(minHeight: 320)
        }
        .onDisappear { player.stop() }
    }

    private func actions(labels: Bool) -> some View {
        HStack(spacing: 10) {
            Button { onEdit() } label: { Label("Edit", systemImage: "scissors") }
                .buttonStyle(.borderedProminent)
                .help("Trim, cut, remove silences, speed up")
            Button { onExport() } label: { Label("Compress", systemImage: "arrow.down.right.and.arrow.up.left") }
                .help("Make a smaller copy or convert to MP4 / audio")
            ShareMenu(recording: recording, compact: !labels)
            Spacer(minLength: 8)
            Button { NSWorkspace.shared.activateFileViewerSelecting([recording.url]) } label: { Image(systemName: "folder") }
                .help("Show in Finder")
            Button { NSWorkspace.shared.open(recording.url) } label: { Image(systemName: "play.rectangle") }
                .help("Open in QuickTime Player")
            Button(role: .destructive) { onTrash() } label: { Image(systemName: "trash") }
                .help("Move to Trash")
        }
        .labelStyle(AdaptiveLabelStyle(showTitle: labels))
        .fixedSize(horizontal: labels, vertical: true)
    }

    private func label(_ t: Tab) -> String {
        switch t {
        case .details: return "Details"
        case .transcript:
            if let s = app.transcripts.status[recording.url], s.isActive { return "Transcript …" }
            return "Transcript"
        case .notes:
            if let s = app.notes.status[recording.url], s.isActive { return "Notes …" }
            return "Notes"
        }
    }

    private var details: some View {
        ScrollView {
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                info("Recorded", Fmt.listDate.string(from: recording.createdAt))
                info("Length", "\(Fmt.duration(recording.duration))  (\(Fmt.clock(recording.duration)))")
                info("File size", "\(Fmt.bytes(recording.size)) · \(recording.fileExtension)")
                if let res = recording.resolutionLabel { info("Resolution", res) }
                if let codec = recording.videoCodec {
                    info("Video", [codec, recording.frameRate.map { String(format: "%.0f fps", $0) }].compactMap { $0 }.joined(separator: " · "))
                }
                info("Audio", recording.audioTracks == 0 ? "None" : (recording.audioTracks == 1 ? "1 track" : "\(recording.audioTracks) tracks (mic + system separately)"))
                if recording.bitrate > 0 { info("Bitrate", Fmt.bitrate(recording.bitrate)) }
                if recording.duration > 0 {
                    info("Storage", "\(Fmt.bytes(Int64(Double(recording.size) / recording.duration * 3600))) per hour")
                }
                info("Transcript", recording.hasTranscript ? "Yes" : "Not yet")
                info("Class notes", recording.hasNotes ? "Yes" : "Not yet")
            }
            .font(.callout)
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func info(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v).textSelection(.enabled)
        }
    }
}

struct RenameSheet: View {
    @Environment(\.dismiss) private var dismiss
    let recording: Recording
    var onSave: (String) -> Void
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename Recording").font(.headline)
            TextField("Name", text: $name).textFieldStyle(.roundedBorder).frame(width: 380)
                .onSubmit(save)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Rename", action: save).keyboardShortcut(.defaultAction).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .onAppear { name = recording.title }
    }

    private func save() {
        onSave(name)
        dismiss()
    }
}

struct AdaptiveLabelStyle: LabelStyle {
    let showTitle: Bool
    func makeBody(configuration: Configuration) -> some View {
        if showTitle { HStack(spacing: 5) { configuration.icon; configuration.title } } else { configuration.icon }
    }
}
