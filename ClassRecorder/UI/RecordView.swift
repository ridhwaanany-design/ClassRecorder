import SwiftUI
@preconcurrency import AVFoundation

struct RecordView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        Group {
            if app.recorder.state == .idle {
                RecordSetupView()
            } else {
                LiveRecordingPanel()
            }
        }
        .navigationTitle("Record")
    }
}

// MARK: - Setup

struct RecordSetupView: View {
    @Environment(AppModel.self) private var app
    @State private var monitorActive = false

    private var options: RecordingOptions { app.settings.options }

    var body: some View {
        @Bindable var settings = app.settings
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let error = app.recorder.lastError {
                        MessageBanner(text: error, symbol: "exclamationmark.triangle.fill", tint: .red) {
                            app.recorder.lastError = nil
                        }
                    }
                    if let warning = app.recorder.warning {
                        MessageBanner(text: warning, symbol: "info.circle.fill", tint: .orange) {
                            app.recorder.warning = nil
                        }
                    }
                    if let saved = app.recorder.lastSaved, app.recorder.lastError == nil {
                        LastSavedBanner(url: saved)
                    }

                    ModePicker(selection: $settings.options.mode)

                    let missing = app.permissions.missing(for: options)
                    if !missing.isEmpty {
                        PermissionInlineBanner(missing: missing)
                    }

                    TitleField(title: $settings.options.title, recent: app.settings.recentTitles)

                    HStack(alignment: .top, spacing: 16) {
                        VStack(spacing: 16) {
                            if options.mode.capturesScreen { ScreenSourceCard(options: $settings.options) }
                            if options.mode.usesCamera { CameraCard(options: $settings.options) }
                            AudioCard(options: $settings.options)
                        }
                        VStack(spacing: 16) {
                            if options.mode.hasVideo { QualityCard(options: $settings.options) }
                            OptionsCard(options: $settings.options)
                        }
                    }
                }
                .padding(24)
            }
            Divider()
            StartBar()
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
                .background(.bar)
        }
        .onAppear { updateMonitor() }
        .onDisappear { MicMonitor.shared.stop() }
        .onChange(of: options.micDeviceID) { updateMonitor() }
        .onChange(of: options.micEnabled) { updateMonitor() }
        .onChange(of: app.permissions.microphone) { updateMonitor() }
        .task { await app.devices.refreshScreens() }
    }

    private func updateMonitor() {
        if options.micEnabled {
            MicMonitor.shared.start(device: app.devices.microphone(for: options.micDeviceID))
        } else {
            MicMonitor.shared.stop()
        }
    }
}

struct ModePicker: View {
    @Binding var selection: CaptureMode

    var body: some View {
        HStack(spacing: 12) {
            ForEach(CaptureMode.allCases) { mode in
                let selected = selection == mode
                Button {
                    selection = mode
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: mode.symbol)
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(selected ? Color.white : Color.accentColor)
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(selected ? Color.accentColor : Color.accentColor.opacity(0.12)))
                        Text(mode.title).font(.headline)
                        Text(mode.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2, reservesSpace: true)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(selected ? Color.accentColor.opacity(0.10) : Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: selected ? 2 : 1)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("mode-\(mode.rawValue)")
            }
        }
    }
}

struct TitleField: View {
    @Binding var title: String
    var recent: [String]

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "text.cursor").foregroundStyle(.secondary)
            TextField("Name this recording (optional) — e.g. Biology, Week 4", text: $title)
                .textFieldStyle(.plain)
                .font(.title3)
            if !recent.isEmpty {
                Menu {
                    ForEach(recent, id: \.self) { t in Button(t) { title = t } }
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Recent names")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
    }
}

struct ScreenSourceCard: View {
    @Environment(AppModel.self) private var app
    @Binding var options: RecordingOptions

    var body: some View {
        SectionCard(title: "Screen", symbol: "display") {
            Picker("Record", selection: $options.screenSource) {
                ForEach(ScreenSourceKind.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if app.permissions.screen != .granted {
                Text("Grant Screen Recording access to choose a display or window.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if options.screenSource == .display {
                Picker("Display", selection: Binding(get: { options.displayID ?? app.devices.displays.first?.id ?? 0 },
                                                     set: { options.displayID = $0 })) {
                    ForEach(app.devices.displays) { Text($0.label).tag($0.id) }
                }
            } else {
                HStack {
                    Picker("Window", selection: Binding(get: { options.windowID ?? 0 }, set: { options.windowID = $0 == 0 ? nil : $0 })) {
                        Text("Choose a window…").tag(UInt32(0))
                        ForEach(app.devices.windows) { Text($0.label).lineLimit(1).tag($0.id) }
                    }
                    Button {
                        Task { await app.devices.refreshScreens() }
                    } label: { Image(systemName: "arrow.clockwise") }
                    .help("Refresh window list")
                }
            }
            Toggle("Show mouse pointer", isOn: $options.showCursor)
            Toggle("Highlight clicks", isOn: $options.highlightClicks)
                .disabled(!options.showCursor)
        }
    }
}

struct CameraCard: View {
    @Environment(AppModel.self) private var app
    @Binding var options: RecordingOptions

    var body: some View {
        SectionCard(title: "Camera", symbol: "camera") {
            if app.devices.cameras.isEmpty {
                Text("No camera found. Connect a webcam, or use your iPhone as a Continuity Camera.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("Camera", selection: Binding(get: { app.devices.camera(for: options.cameraDeviceID)?.uniqueID ?? "" },
                                                    set: { options.cameraDeviceID = $0 })) {
                    ForEach(app.devices.cameras, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                }
                if options.mode.showsCameraBubble {
                    Picker("Bubble size", selection: $options.bubbleSize) {
                        ForEach(BubbleSize.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text("The round camera bubble appears on screen and in the recording. Drag it anywhere.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if app.permissions.camera == .granted {
                    CameraPreview(device: app.devices.camera(for: options.cameraDeviceID))
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .frame(maxHeight: 180)
                }
            }
        }
    }
}

struct AudioCard: View {
    @Environment(AppModel.self) private var app
    @Binding var options: RecordingOptions

    var body: some View {
        SectionCard(title: "Audio", symbol: "speaker.wave.2") {
            Toggle(isOn: $options.micEnabled) {
                Label("Microphone", systemImage: "mic")
            }
            if options.micEnabled {
                Picker("Mic", selection: Binding(get: { app.devices.microphone(for: options.micDeviceID)?.uniqueID ?? "" },
                                                 set: { options.micDeviceID = $0 })) {
                    ForEach(app.devices.microphones, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                }
                HStack(spacing: 8) {
                    Image(systemName: "waveform").foregroundStyle(.secondary).font(.caption)
                    LevelMeter(level: MicMonitor.shared.level)
                }
                .help("Speak to test your microphone")
            }
            Divider()
            Toggle(isOn: $options.systemAudioEnabled) {
                Label("System audio (Zoom, Teams, browser…)", systemImage: "macwindow.badge.plus")
            }
            if options.micEnabled && options.systemAudioEnabled {
                Toggle("Mix both into one track (best for sharing)", isOn: $options.mixAudioTracks)
                    .font(.callout)
            }
            if !options.micEnabled && !options.systemAudioEnabled && !options.mode.hasVideo {
                Text("Turn on at least one audio source.").font(.caption).foregroundStyle(.red)
            }
        }
    }
}

struct QualityCard: View {
    @Environment(AppModel.self) private var app
    @Binding var options: RecordingOptions

    private var estimate: (dims: String, perHour: Int64) {
        let srcW: Double, srcH: Double
        if options.mode == .camera {
            srcW = 1920; srcH = 1080
        } else if options.screenSource == .window, let w = app.devices.windows.first(where: { $0.id == options.windowID }) {
            srcW = Double(w.pixelWidth); srcH = Double(w.pixelHeight)
        } else if let d = app.devices.displays.first(where: { $0.id == options.displayID }) ?? app.devices.displays.first {
            srcW = Double(d.pixelWidth); srcH = Double(d.pixelHeight)
        } else {
            let s = NSScreen.main
            srcW = Double((s?.frame.width ?? 1440) * (s?.backingScaleFactor ?? 2))
            srcH = Double((s?.frame.height ?? 900) * (s?.backingScaleFactor ?? 2))
        }
        let size = VideoMath.outputSize(sourceWidth: srcW, sourceHeight: srcH, maxHeight: options.resolution.maxHeight)
        let fps = options.mode == .camera ? 30 : options.frameRate
        let rate = VideoMath.videoBitrate(width: size.width, height: size.height, fps: fps, codec: options.codec, quality: options.quality)
        return ("\(size.width)×\(size.height)", VideoMath.bytesPerHour(videoBitrate: rate, audioTracks: options.audioTrackCount))
    }

    var body: some View {
        SectionCard(title: "Video Quality", symbol: "sparkles.tv") {
            Picker("Resolution", selection: $options.resolution) {
                ForEach(ResolutionCap.allCases) { Text($0.title).tag($0) }
            }
            if options.mode != .camera {
                Picker("Frame rate", selection: $options.frameRate) {
                    Text("15 fps (slides)").tag(15)
                    Text("24 fps").tag(24)
                    Text("30 fps").tag(30)
                    Text("60 fps (smooth)").tag(60)
                }
            }
            Picker("Codec", selection: $options.codec) {
                ForEach(VideoCodecOption.allCases) { Text($0.title).tag($0) }
            }
            Picker("Quality", selection: $options.quality) {
                ForEach(QualityOption.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            let e = estimate
            Label("\(e.dims) · up to about \(Fmt.bytes(e.perHour)) per hour", systemImage: "internaldrive")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

struct OptionsCard: View {
    @Binding var options: RecordingOptions

    var body: some View {
        SectionCard(title: "Options", symbol: "slider.horizontal.3") {
            Picker("Countdown", selection: $options.countdownSeconds) {
                Text("None").tag(0)
                Text("3 seconds").tag(3)
                Text("5 seconds").tag(5)
                Text("10 seconds").tag(10)
            }
            Picker("Stop automatically", selection: $options.autoStopMinutes) {
                Text("Never").tag(0)
                Text("After 30 min").tag(30)
                Text("After 45 min").tag(45)
                Text("After 1 hour").tag(60)
                Text("After 1½ hours").tag(90)
                Text("After 2 hours").tag(120)
                Text("After 3 hours").tag(180)
            }
            if options.mode.hasVideo {
                Picker("File format", selection: $options.container) {
                    ForEach(OutputContainer.allCases) { Text($0.title).tag($0) }
                }
            } else {
                Text("Audio recordings are saved as M4A.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct StartBar: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let o = app.settings.options
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(o.sourceSummary).font(.headline)
                Text("Saves to \(app.settings.recordingsFolder.path(percentEncoded: false).replacingOccurrences(of: NSHomeDirectory(), with: "~"))")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Text("⌥⇧⌘R").font(.caption.monospaced()).foregroundStyle(.secondary)
            Button {
                app.recorder.start()
            } label: {
                Label("Start Recording", systemImage: "record.circle.fill")
                    .font(.headline)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.large)
            .keyboardShortcut(.return, modifiers: [.command])
            .accessibilityIdentifier("start-recording")
        }
    }
}

struct MessageBanner: View {
    let text: String
    let symbol: String
    let tint: Color
    var onClose: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text).font(.callout).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            Button(action: onClose) { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(tint.opacity(0.10)))
    }
}

struct LastSavedBanner: View {
    @Environment(AppModel.self) private var app
    let url: URL

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Text("Saved “\(url.deletingPathExtension().lastPathComponent)”").font(.callout).lineLimit(1)
            Spacer()
            Button("Show") {
                app.selectedRecording = url
                app.section = .library
            }
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.green.opacity(0.10)))
    }
}

// MARK: - Live

struct LiveRecordingPanel: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let r = app.recorder
        VStack(spacing: 28) {
            Spacer()
            HStack(spacing: 12) {
                if r.state.isCapturing { RecordingDot(paused: r.state == .paused, size: 18) }
                else { ProgressView().controlSize(.small) }
                Text(r.state.label).font(.title2.weight(.semibold))
                    .foregroundStyle(r.state == .recording ? .red : .primary)
            }
            Text(Fmt.clock(r.elapsed))
                .font(.system(size: 84, weight: .light, design: .rounded).monospacedDigit())
                .contentTransition(.numericText())
                .accessibilityIdentifier("live-timer")
            if let o = r.activeOptions {
                Text([o.title.isEmpty ? nil : o.title, o.sourceSummary, r.outputDimensions].compactMap { $0 }.joined(separator: "  ·  "))
                    .foregroundStyle(.secondary)
            }
            if let o = r.activeOptions {
                VStack(spacing: 12) {
                    if o.micEnabled {
                        MeterRow(title: r.micMuted ? "Mic (muted)" : "Microphone", symbol: r.micMuted ? "mic.slash.fill" : "mic.fill", level: r.micLevel)
                    }
                    if o.systemAudioEnabled {
                        MeterRow(title: "System audio", symbol: "speaker.wave.2.fill", level: r.systemLevel)
                    }
                }
                .frame(maxWidth: 420)
            }
            if r.micSilentFor > 20 {
                Label("No sound from the microphone for \(Int(r.micSilentFor)) s — check it isn't muted.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            if let w = r.warning {
                Label(w, systemImage: "info.circle.fill").foregroundStyle(.orange).multilineTextAlignment(.center)
            }
            if r.state.isCapturing {
                Text("File size: \(Fmt.bytes(r.fileSize))").font(.caption).foregroundStyle(.secondary)
            }
            RecordingControlButtons(large: true)
            Spacer()
        }
        .padding(32)
        .frame(maxWidth: .infinity)
    }
}

struct MeterRow: View {
    let title: String
    let symbol: String
    let level: AudioUtils.Level

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).frame(width: 18).foregroundStyle(.secondary)
            Text(title).font(.callout).frame(width: 110, alignment: .leading)
            LevelMeter(level: level, height: 10)
        }
    }
}

struct RecordingControlButtons: View {
    @Environment(AppModel.self) private var app
    var large = false

    var body: some View {
        let r = app.recorder
        HStack(spacing: 12) {
            switch r.state {
            case .countdown, .preparing:
                Button(role: .cancel) { r.cancelStart() } label: { Label("Cancel", systemImage: "xmark") }
                    .controlSize(large ? .large : .regular)
            case .recording, .paused:
                if r.activeOptions?.micEnabled == true {
                    Button { r.toggleMicMute() } label: {
                        Label(r.micMuted ? "Unmute" : "Mute Mic", systemImage: r.micMuted ? "mic.slash.fill" : "mic.fill")
                    }
                    .controlSize(large ? .large : .regular)
                    .help("Mute the microphone without stopping")
                }
                Button { r.togglePause() } label: {
                    Label(r.state == .paused ? "Resume" : "Pause", systemImage: r.state == .paused ? "play.fill" : "pause.fill")
                }
                .controlSize(large ? .large : .regular)
                .accessibilityIdentifier("pause-recording")
                Button { r.stop() } label: {
                    Label("Stop", systemImage: "stop.fill").padding(.horizontal, large ? 10 : 0)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(large ? .large : .regular)
                .keyboardShortcut(.escape, modifiers: [.command])
                .accessibilityIdentifier("stop-recording")
            case .finishing:
                ProgressView().controlSize(.small)
                Text("Saving your recording…").foregroundStyle(.secondary)
            case .idle:
                EmptyView()
            }
        }
    }
}
