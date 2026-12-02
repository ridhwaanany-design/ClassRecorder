import SwiftUI
@preconcurrency import AVFoundation

/// Ready-made compression choices, plus Custom.
enum ExportPreset: String, CaseIterable, Identifiable {
    case smallHEVC1080, compatible1080, small720, tiny540, audioOnly, mp4Copy, custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smallHEVC1080: return "Smaller file — 1080p HEVC"
        case .compatible1080: return "Share anywhere — 1080p H.264 MP4"
        case .small720: return "Compact — 720p H.264 MP4"
        case .tiny540: return "Tiny — 540p H.264 MP4"
        case .audioOnly: return "Audio only — M4A"
        case .mp4Copy: return "Convert to MP4 (no quality loss)"
        case .custom: return "Custom…"
        }
    }

    var detail: String {
        switch self {
        case .smallHEVC1080: return "Great quality at a fraction of the size. Plays on any Apple device."
        case .compatible1080: return "Works in every browser, Windows, Android and upload sites."
        case .small720: return "Good for long classes you mainly listen to."
        case .tiny540: return "Smallest video. Slides stay readable, fine detail is lost."
        case .audioOnly: return "Just the sound — perfect for listening on the go."
        case .mp4Copy: return "Same video and audio, MP4 container. Fast."
        case .custom: return "Pick resolution, codec and quality yourself."
        }
    }

    var symbol: String {
        switch self {
        case .smallHEVC1080: return "sparkles"
        case .compatible1080: return "globe"
        case .small720: return "rectangle.compress.vertical"
        case .tiny540: return "arrow.down.right.and.arrow.up.left"
        case .audioOnly: return "waveform"
        case .mp4Copy: return "doc.on.doc"
        case .custom: return "slider.horizontal.3"
        }
    }

    func isAvailable(for recording: Recording) -> Bool {
        switch self {
        case .audioOnly: return recording.audioTracks > 0
        case .mp4Copy: return recording.hasVideo && recording.url.pathExtension.lowercased() != "mp4"
        default: return recording.hasVideo
        }
    }
}

struct CustomExport: Equatable {
    var resolution: ResolutionCap = .p1080
    var codec: VideoCodecOption = .h264
    var quality: QualityOption = .standard
    var container: OutputContainer = .mp4
}

struct ExportPlan {
    var options: MediaTranscoder.Options
    var fileExtension: String
    var suffix: String
    var estimatedBytes: Int64

    static func make(_ preset: ExportPreset, custom: CustomExport, recording r: Recording) -> ExportPlan {
        let audioRate = r.audioTracks > 0 ? 160_000 : 0
        func video(_ maxH: Int?, _ codec: VideoCodecOption, _ q: QualityOption, _ type: AVFileType, _ ext: String, _ suffix: String) -> ExportPlan {
            let natural = CGSize(width: r.width ?? 1920, height: r.height ?? 1080)
            let sourceVideoRate = Float(max(r.bitrate - Double(r.audioTracks * 128_000), 0))
            let plan = MediaTranscoder.plannedVideo(naturalSize: natural, sourceBitrate: sourceVideoRate, maxHeight: maxH, codec: codec, quality: q)
            let bytes = Int64(Double(plan.bitrate + audioRate) / 8 * r.duration)
            return ExportPlan(options: .init(fileType: type, video: .reencode(maxHeight: maxH, codec: codec, quality: q),
                                             audio: r.audioTracks > 0 ? .mix(bitrate: audioRate) : .none),
                              fileExtension: ext, suffix: "\(suffix) \(plan.height)p", estimatedBytes: bytes)
        }
        switch preset {
        case .smallHEVC1080: return video(1080, .hevc, .standard, .mov, "mov", "HEVC")
        case .compatible1080: return video(1080, .h264, .standard, .mp4, "mp4", "H.264")
        case .small720: return video(720, .h264, .standard, .mp4, "mp4", "H.264")
        case .tiny540: return video(540, .h264, .compact, .mp4, "mp4", "H.264")
        case .custom:
            return video(custom.resolution.maxHeight, custom.codec, custom.quality, custom.container.fileType,
                         custom.container.fileExtension, custom.codec.shortTitle)
        case .audioOnly:
            return ExportPlan(options: .init(fileType: .m4a, video: .none, audio: .mix(bitrate: 128_000)),
                              fileExtension: "m4a", suffix: "Audio", estimatedBytes: Int64(128_000.0 / 8 * r.duration))
        case .mp4Copy:
            return ExportPlan(options: .init(fileType: .mp4, video: .passthrough, audio: r.audioTracks > 1 ? .mix(bitrate: 192_000) : .passthrough),
                              fileExtension: "mp4", suffix: "MP4", estimatedBytes: r.size)
        }
    }
}

struct ExportSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let recording: Recording

    @State private var preset: ExportPreset = .compatible1080
    @State private var custom = CustomExport()
    @State private var trashOriginal = false
    @State private var progress: Double?
    @State private var transcoder: MediaTranscoder?
    @State private var resultURL: URL?
    @State private var errorText: String?

    private var plan: ExportPlan { ExportPlan.make(preset, custom: custom, recording: recording) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Compress / Export").font(.title3.weight(.semibold))
                    Text("\(recording.title) · \(Fmt.duration(recording.duration)) · \(Fmt.bytes(recording.size))")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
            }

            VStack(spacing: 6) {
                ForEach(ExportPreset.allCases.filter { $0.isAvailable(for: recording) || ($0 == .custom && recording.hasVideo) }) { p in
                    PresetRow(preset: p, selected: preset == p,
                              estimate: ExportPlan.make(p, custom: custom, recording: recording).estimatedBytes,
                              original: recording.size) { preset = p }
                }
            }
            .disabled(progress != nil)

            if preset == .custom {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("Resolution")
                        Picker("", selection: $custom.resolution) { ForEach(ResolutionCap.allCases) { Text($0.title).tag($0) } }.labelsHidden()
                    }
                    GridRow {
                        Text("Codec")
                        Picker("", selection: $custom.codec) { ForEach(VideoCodecOption.allCases) { Text($0.title).tag($0) } }.labelsHidden()
                    }
                    GridRow {
                        Text("Quality")
                        Picker("", selection: $custom.quality) { ForEach(QualityOption.allCases) { Text($0.title).tag($0) } }.labelsHidden().pickerStyle(.segmented)
                    }
                    GridRow {
                        Text("Format")
                        Picker("", selection: $custom.container) { ForEach(OutputContainer.allCases) { Text($0.title).tag($0) } }.labelsHidden()
                    }
                }
                .padding(.leading, 34)
            }

            Toggle("Move the original to the Trash when done (frees \(Fmt.bytes(recording.size)))", isOn: $trashOriginal)
                .disabled(progress != nil)

            if let progress {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: progress)
                    Text("Exporting… \(Int(progress * 100))%").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let resultURL {
                Label("Saved “\(resultURL.lastPathComponent)” — \(Fmt.bytes(RecorderController.size(of: resultURL)))", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            if let errorText {
                Label(errorText, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }

            HStack {
                if resultURL != nil {
                    Button("Show in Finder") { if let u = resultURL { NSWorkspace.shared.activateFileViewerSelecting([u]) } }
                }
                Spacer()
                if progress != nil {
                    Button("Cancel Export") { transcoder?.cancel() }
                } else {
                    Button(resultURL == nil ? "Cancel" : "Done") { dismiss() }.keyboardShortcut(.cancelAction)
                    if resultURL == nil {
                        Button("Export") { Task { await export() } }
                            .keyboardShortcut(.defaultAction)
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 560)
        .onAppear {
            if !preset.isAvailable(for: recording) {
                preset = ExportPreset.allCases.first { $0.isAvailable(for: recording) } ?? .audioOnly
            }
        }
    }

    private func export() async {
        errorText = nil
        let plan = self.plan
        let folder = recording.url.deletingLastPathComponent()
        let dest = FileNaming.uniqueURL(in: folder, base: "\(recording.title) (\(plan.suffix))", ext: plan.fileExtension)
        let t = MediaTranscoder()
        transcoder = t
        progress = 0
        do {
            try await t.run(source: recording.url, destination: dest, options: plan.options) { p in
                DispatchQueue.main.async { progress = p }
            }
            resultURL = dest
            if trashOriginal { try? app.library.moveToTrash(recording) }
            await app.library.refreshNow()
            app.selectedRecording = dest
        } catch {
            errorText = error.localizedDescription
        }
        progress = nil
        transcoder = nil
    }
}

private struct PresetRow: View {
    let preset: ExportPreset
    let selected: Bool
    let estimate: Int64
    let original: Int64
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                Image(systemName: preset.symbol).frame(width: 20).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(preset.title).font(.callout.weight(.medium))
                    Text(preset.detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if preset != .mp4Copy {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("≈ \(Fmt.bytes(estimate))").font(.callout.monospacedDigit())
                        if original > 0 && estimate < original {
                            Text("−\(Int((1 - Double(estimate) / Double(original)) * 100))%").font(.caption).foregroundStyle(.green)
                        }
                    }
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color.accentColor.opacity(0.10) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
