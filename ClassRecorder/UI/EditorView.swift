@preconcurrency import AVFoundation
import AVKit
import SwiftUI

@MainActor @Observable
final class EditorModel {
    let recording: Recording
    let player: AVPlayer
    private(set) var plan: EditPlan
    private(set) var envelope: AudioEnvelope = .empty
    private(set) var analyzing = true
    private(set) var currentTime: Double = 0
    private(set) var isPlaying = false
    var selection: EditPlan.Range?
    var showSilencePanel = false
    var silenceThreshold: Float = -45
    var minimumSilence: Double = 0.8
    private(set) var saving: Double?
    private(set) var savedMessage: String?
    var errorText: String?
    @ObservationIgnored private var undoStack: [EditPlan] = []
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var analysisTask: Task<Void, Never>?

    init(recording: Recording) {
        self.recording = recording
        plan = EditPlan(sourceDuration: recording.duration)
        let item = AVPlayerItem(url: recording.url)
        item.audioTimePitchAlgorithm = .spectral
        player = AVPlayer(playerItem: item)
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
        analysisTask = Task { [weak self] in
            let asset = AVURLAsset(url: recording.url)
            let env = (try? await AudioEnvelope.analyze(asset)) ?? .empty
            guard let self else { return }
            self.envelope = env
            self.silenceThreshold = env.suggestedThreshold
            self.analyzing = false
        }
    }

    func teardown() {
        analysisTask?.cancel()
        player.pause()
        if let observer { player.removeTimeObserver(observer) }
        observer = nil
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var silencePreview: [EditPlan.Range] {
        envelope.silences(threshold: silenceThreshold, minimumSilence: minimumSilence)
            .filter { s in plan.keep.contains { $0.start < s.end && $0.end > s.start } }
    }

    // MARK: Playback — the preview plays the original file and jumps over removed parts,
    // at the chosen speed, so every edit is audible instantly with nothing rendered.

    private func tick(_ t: Double) {
        guard t.isFinite else { return }
        currentTime = t
        guard isPlaying else { return }
        if !plan.isKept(t) {
            if let next = plan.nextKept(from: t) { seek(next, keepPlaying: true) } else { pause(); seek(plan.keep.first?.start ?? 0) }
        }
    }

    func togglePlay() { isPlaying ? pause() : play() }

    func play() {
        if !plan.isKept(currentTime) || currentTime >= plan.sourceDuration - 0.05 {
            seek(plan.nextKept(from: currentTime) ?? plan.keep.first?.start ?? 0)
        }
        player.playImmediately(atRate: Float(plan.speed))
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    func seek(_ t: Double, keepPlaying: Bool = false) {
        let clamped = min(max(0, t), plan.sourceDuration)
        currentTime = clamped
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        if keepPlaying && isPlaying { player.rate = Float(plan.speed) }
    }

    // MARK: Edits

    private func apply(_ change: (inout EditPlan) -> Void) {
        var next = plan
        change(&next)
        guard next != plan else { return }
        guard next.keptDuration > 0 else { errorText = "That would remove everything."; return }
        undoStack.append(plan)
        plan = next
        selection = nil
        if isPlaying { player.rate = Float(plan.speed) }
    }

    func trimStartHere() { let t = currentTime; apply { $0.trim(start: t, end: $0.sourceDuration) } }
    func trimEndHere() { let t = currentTime; apply { $0.trim(start: 0, end: t) } }

    func cutSelection() {
        guard let s = selection else { return }
        apply { $0.cut(start: s.start, end: s.end) }
    }

    func keepOnlySelection() {
        guard let s = selection else { return }
        apply { $0.trim(start: s.start, end: s.end) }
    }

    func removeSilences() {
        let ranges = silencePreview
        guard !ranges.isEmpty else { return }
        apply { $0.cut(ranges) }
        showSilencePanel = false
    }

    func setSpeed(_ speed: Double) { apply { $0.speed = speed } }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        plan = last
        if isPlaying { player.rate = Float(plan.speed) }
    }

    func reset() { apply { $0 = EditPlan(sourceDuration: $0.sourceDuration) } }

    // MARK: Save

    func save(replacing: Bool, app: AppModel) async {
        pause()
        errorText = nil
        savedMessage = nil
        saving = 0
        let folder = recording.url.deletingLastPathComponent()
        let ext = recording.url.pathExtension
        let dest = replacing
            ? folder.appendingPathComponent(".edit-\(UUID().uuidString.prefix(6)).\(ext)")
            : FileNaming.uniqueURL(in: folder, base: "\(recording.title) (edited)", ext: ext)
        let started = Date()
        do {
            try await EditRenderer.render(source: recording.url, plan: plan, destination: dest) { p in
                DispatchQueue.main.async { [weak self] in self?.saving = p }
            }
            var final = dest
            if replacing {
                try FileManager.default.trashItem(at: recording.url, resultingItemURL: nil)
                Sidecars.trash(for: recording.url)
                try FileManager.default.moveItem(at: dest, to: recording.url)
                final = recording.url
            }
            await app.library.refreshNow()
            if app.settings.autoTranscribe, (app.library.recording(at: final)?.audioTracks ?? 0) > 0 {
                app.transcripts.transcribe(final)
            }
            app.selectedRecording = final
            savedMessage = "Saved “\(final.deletingPathExtension().lastPathComponent)” in \(String(format: "%.1f", Date().timeIntervalSince(started))) s"
        } catch {
            try? FileManager.default.removeItem(at: dest)
            errorText = error.localizedDescription
        }
        saving = nil
    }
}

struct EditorView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var model: EditorModel
    @State private var confirmReplace = false

    init(recording: Recording) {
        _model = State(initialValue: EditorModel(recording: recording))
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                if !model.recording.hasVideo {
                    Image(systemName: "waveform").font(.system(size: 60)).foregroundStyle(.white.opacity(0.5))
                }
                PlayerSurface(player: model.player)
            }
            .frame(minHeight: 300)

            VStack(spacing: 12) {
                transport
                TimelineView(model: model)
                    .frame(height: 96)
                tools
                if model.showSilencePanel { silencePanel }
                Divider()
                footer
            }
            .padding(16)
        }
        .frame(minWidth: 900, minHeight: 680)
        .onDisappear { model.teardown() }
        .confirmationDialog("Replace the original recording?", isPresented: $confirmReplace) {
            Button("Replace Original", role: .destructive) { Task { await model.save(replacing: true, app: app) } }
        } message: {
            Text("The original moves to the Trash, so you can still get it back.")
        }
    }

    private var transport: some View {
        HStack(spacing: 12) {
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").frame(width: 20)
            }
            .keyboardShortcut(.space, modifiers: [])
            .help("Play / pause (Space) — plays the edit, skipping removed parts")
            Text("\(Fmt.clock(model.currentTime)) / \(Fmt.clock(model.plan.sourceDuration))")
                .font(.callout.monospacedDigit())
            Picker(selection: Binding(get: { model.plan.speed }, set: { model.setSpeed($0) })) {
                ForEach([1.0, 1.25, 1.5, 1.75, 2.0], id: \.self) { Text(Self.speedLabel($0) + " speed").tag($0) }
            } label: {
                Image(systemName: "gauge.with.dots.needle.67percent")
            }
            .pickerStyle(.menu)
            .fixedSize()
            .help("Speed of the saved file — voices keep their natural pitch")
            Spacer()
            if model.analyzing {
                ProgressView().controlSize(.small)
                Text("Reading audio…").font(.caption).foregroundStyle(.secondary)
            }
            if let s = model.selection {
                Text("Selected \(Fmt.clock(s.start))–\(Fmt.clock(s.end)) (\(Fmt.duration(s.duration)))")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            } else {
                Text("Drag on the waveform to select a part").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var tools: some View {
        HStack(spacing: 8) {
            Button { model.trimStartHere() } label: { Label("Start", systemImage: "arrow.right.to.line") }
                .keyboardShortcut("i", modifiers: [])
                .help("Trim: remove everything before the playhead (I)")
            Button { model.trimEndHere() } label: { Label("End", systemImage: "arrow.left.to.line") }
                .keyboardShortcut("o", modifiers: [])
                .help("Trim: remove everything after the playhead (O)")
            Divider().frame(height: 18)
            Button { model.cutSelection() } label: { Label("Cut", systemImage: "scissors") }
                .keyboardShortcut(.delete, modifiers: [])
                .disabled(model.selection == nil)
                .help("Remove the selected part (Delete)")
            Button { model.keepOnlySelection() } label: { Label("Clip", systemImage: "selection.pin.in.out") }
                .disabled(model.selection == nil)
                .help("Keep only the selected part")
            Divider().frame(height: 18)
            Toggle(isOn: Binding(get: { model.showSilencePanel }, set: { model.showSilencePanel = $0 })) {
                Label("Remove Silences", systemImage: "waveform.badge.minus")
            }
            .toggleStyle(.button)
            .disabled(model.analyzing || model.envelope.levels.isEmpty)
            Spacer()
            Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!model.canUndo)
                .help("Undo (⌘Z)")
            Button("Reset") { model.reset() }.disabled(model.plan.isIdentity)
        }
    }

    static func speedLabel(_ s: Double) -> String {
        s == 1 ? "1×" : (s == 2 ? "2×" : String(format: "%g×", s))
    }

    private var silencePanel: some View {
        let preview = model.silencePreview
        let total = preview.reduce(0) { $0 + $1.duration }
        return HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Quieter than \(Int(model.silenceThreshold)) dB").font(.caption)
                Slider(value: Binding(get: { Double(model.silenceThreshold) }, set: { model.silenceThreshold = Float($0) }), in: -65...(-20))
                    .frame(width: 200)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("For at least \(String(format: "%.1f", model.minimumSilence)) s").font(.caption)
                Slider(value: Binding(get: { model.minimumSilence }, set: { model.minimumSilence = $0 }), in: 0.3...4)
                    .frame(width: 200)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("\(preview.count) pauses found").font(.callout.weight(.medium))
                Text("Saves \(Fmt.duration(total))").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Remove \(preview.count) Pauses") { model.removeSilences() }
                .buttonStyle(.borderedProminent)
                .disabled(preview.isEmpty)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.08)))
    }

    private var footer: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                let p = model.plan
                Text("\(Fmt.clock(p.sourceDuration)) → \(Fmt.clock(p.outputDuration))")
                    .font(.headline.monospacedDigit())
                Text(summary).font(.caption).foregroundStyle(.secondary)
            }
            if let saving = model.saving {
                ProgressView(value: saving).frame(width: 160)
                Text("\(Int(saving * 100))%").font(.caption.monospacedDigit())
            }
            if let m = model.savedMessage {
                Label(m, systemImage: "checkmark.circle.fill").foregroundStyle(.green).lineLimit(1)
            }
            if let e = model.errorText {
                Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).lineLimit(2)
            }
            Spacer()
            Button(model.savedMessage == nil ? "Cancel" : "Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Replace Original…") { confirmReplace = true }
                .disabled(model.plan.isIdentity || model.saving != nil)
            Button("Save as New") { Task { await model.save(replacing: false, app: app) } }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("s", modifiers: .command)
                .disabled(model.plan.isIdentity || model.saving != nil)
        }
    }

    private var summary: String {
        let p = model.plan
        var parts: [String] = []
        if p.removedDuration > 0.05 { parts.append("\(Fmt.duration(p.removedDuration)) removed in \(p.removed.count) part\(p.removed.count == 1 ? "" : "s")") }
        if p.speed != 1 { parts.append("\(Self.speedLabel(p.speed)) speed") }
        if parts.isEmpty { return "No changes yet" }
        return parts.joined(separator: " · ") + (p.speed == 1 ? " · saves instantly (no re-encoding)" : "")
    }
}

/// Waveform with kept/removed regions, selection and playhead.
struct TimelineView: View {
    @Bindable var model: EditorModel
    @State private var dragStart: Double?

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let duration = max(model.plan.sourceDuration, 0.001)
            let x: (Double) -> CGFloat = { CGFloat($0 / duration) * width }
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05))
                Canvas { ctx, size in
                    let bars = model.envelope.waveform(buckets: Int(size.width / 3))
                    guard !bars.isEmpty else { return }
                    let step = size.width / CGFloat(bars.count)
                    for (i, v) in bars.enumerated() {
                        let h = max(2, CGFloat(v) * (size.height - 12))
                        let rect = CGRect(x: CGFloat(i) * step, y: (size.height - h) / 2, width: max(1, step - 1), height: h)
                        let t = Double(i) / Double(bars.count) * duration
                        ctx.fill(Path(roundedRect: rect, cornerRadius: 1),
                                 with: .color(model.plan.isKept(t) ? Color.accentColor.opacity(0.85) : Color.secondary.opacity(0.35)))
                    }
                }
                ForEach(model.plan.removed, id: \.self) { r in
                    Rectangle()
                        .fill(Color.primary.opacity(0.12))
                        .frame(width: max(1, x(r.end) - x(r.start)))
                        .offset(x: x(r.start))
                }
                if model.showSilencePanel {
                    ForEach(model.silencePreview, id: \.self) { r in
                        Rectangle()
                            .fill(Color.orange.opacity(0.35))
                            .frame(width: max(1, x(r.end) - x(r.start)))
                            .offset(x: x(r.start))
                    }
                }
                if let s = model.selection {
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.18))
                        .overlay(Rectangle().strokeBorder(Color.accentColor, lineWidth: 1.5))
                        .frame(width: max(2, x(s.end) - x(s.start)))
                        .offset(x: x(s.start))
                }
                Rectangle()
                    .fill(Color.primary)
                    .frame(width: 2)
                    .offset(x: x(model.currentTime) - 1)
                    .shadow(radius: 1)
            }
            .frame(height: geo.size.height)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        let t = Double(min(max(g.location.x, 0), width) / width) * duration
                        if dragStart == nil { dragStart = Double(min(max(g.startLocation.x, 0), width) / width) * duration }
                        if abs(g.translation.width) > 3, let s = dragStart {
                            model.selection = EditPlan.Range(start: min(s, t), end: max(s, t))
                        }
                    }
                    .onEnded { g in
                        let t = Double(min(max(g.location.x, 0), width) / width) * duration
                        if abs(g.translation.width) <= 3 {
                            model.selection = nil
                            model.seek(t)
                        }
                        dragStart = nil
                    }
            )
            .accessibilityLabel("Timeline")
        }
    }
}

struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .none
        v.player = player
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) {
        if v.player !== player { v.player = player }
    }
}
