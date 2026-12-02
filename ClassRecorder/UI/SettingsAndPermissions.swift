import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var s = app.settings
        Form {
            Section("Storage") {
                LabeledContent("Recordings folder") {
                    HStack {
                        Text(s.recordingsFolder.path(percentEncoded: false).replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("Change…") { chooseFolder() }
                        Button { NSWorkspace.shared.open(s.recordingsFolder) } label: { Image(systemName: "folder") }
                            .help("Open in Finder")
                    }
                }
                if let free = DiskSpace.available(at: s.recordingsFolder) {
                    LabeledContent("Free space", value: Fmt.bytes(free))
                }
            }
            Section("While recording") {
                Toggle("Show floating controls (timer, pause, stop)", isOn: $s.showFloatingControls)
                Toggle("Hide the ClassRecorder window when screen recording starts", isOn: $s.hideWindowWhileRecording)
                Toggle("Notify me when a recording is saved", isOn: $s.notifyWhenSaved)
                    .onChange(of: s.notifyWhenSaved) { if s.notifyWhenSaved { Notifier.requestAuthorization() } }
            }
            Section("App") {
                Toggle("Show icon in the Dock", isOn: $s.showDockIcon)
                Toggle("Open at login", isOn: Binding(get: { s.launchAtLogin }, set: { s.launchAtLogin = $0 }))
                Text("ClassRecorder always lives in the menu bar, even when its window is closed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Keyboard shortcuts (work in any app)") {
                LabeledContent("Start / stop recording", value: "⌥⇧⌘R")
                LabeledContent("Pause / resume", value: "⌥⇧⌘P")
                LabeledContent("Start / stop from the menu bar", value: "⌥-click the icon")
            }
            Section("Transcripts & class notes") {
                TranscriptSettings()
            }
            Section("AI & automation") {
                AutomationSettings()
            }
            Section("Permissions") {
                PermissionsList()
            }
            Section {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use Folder"
        panel.directoryURL = app.settings.recordingsFolder
        if panel.runModal() == .OK, let url = panel.url {
            app.settings.recordingsFolder = url
            app.library.setFolder(url)
        }
    }
}

struct PermissionsList: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(spacing: 10) {
            ForEach(Permissions.Kind.allCases) { kind in
                PermissionRow(kind: kind)
            }
            if app.permissions.screen == .needsRelaunch || app.permissions.screen == .denied {
                HStack {
                    Text("Turned on Screen Recording in System Settings? macOS needs ClassRecorder to reopen once.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Reopen ClassRecorder") { Permissions.relaunch() }
                }
            }
        }
    }
}

struct PermissionRow: View {
    @Environment(AppModel.self) private var app
    let kind: Permissions.Kind

    var body: some View {
        let status = app.permissions.status(kind)
        HStack(spacing: 12) {
            Image(systemName: kind.symbol)
                .font(.title3)
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.accentColor.opacity(0.12)))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title).font(.callout.weight(.medium))
                Text(kind.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            switch status {
            case .granted:
                Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green).labelStyle(.titleAndIcon)
            case .notDetermined:
                Button("Allow…") { Task { await app.permissions.request(kind) } }
            case .denied:
                Button("Open Settings") { app.permissions.openSettings(kind) }
            case .needsRelaunch:
                Button("Reopen App") { Permissions.relaunch() }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct PermissionInlineBanner: View {
    @Environment(AppModel.self) private var app
    let missing: [Permissions.Kind]

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.shield").foregroundStyle(.orange)
            Text("This mode needs: \(missing.map(\.title).joined(separator: ", ")).")
                .font(.callout)
            Spacer()
            Button("Set Up Permissions…") { app.showingPermissionsSheet = true }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.10)))
    }
}

struct PermissionsSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Welcome to ClassRecorder").font(.title2.weight(.semibold))
                    Text("Allow access once and you're ready to record your classes. You can change these any time in System Settings → Privacy & Security.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            PermissionsList()
            HStack {
                Button("Refresh") {
                    app.permissions.refresh()
                    Task { await app.permissions.probeScreenAccess(); await app.devices.refreshScreens() }
                }
                Spacer()
                Button("Done") {
                    app.settings.hasCompletedOnboarding = true
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 560)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            app.permissions.refresh()
        }
    }
}

// MARK: - Menu bar popover

struct MenuBarView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let r = app.recorder
        VStack(alignment: .leading, spacing: 14) {
            if r.state == .idle {
                IdleMenuContent()
            } else {
                ActiveMenuContent()
            }
            Divider()
            HStack(spacing: 14) {
                Button { app.showMain(.record) } label: { Label("Open", systemImage: "macwindow") }
                Button { app.showMain(.library) } label: { Label("Recordings", systemImage: "film.stack") }
                Spacer()
                Button { app.showMain(.settings) } label: { Image(systemName: "gearshape") }.help("Settings")
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }.help("Quit ClassRecorder")
            }
            .buttonStyle(.borderless)
            .font(.callout)
        }
        .padding(16)
        .frame(width: 340)
    }
}

private struct IdleMenuContent: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var s = app.settings
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("ClassRecorder").font(.headline)
                Spacer()
                Text("Ready").font(.caption).foregroundStyle(.secondary)
            }
            if let err = app.recorder.lastError {
                Text(err).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                ForEach(CaptureMode.allCases) { mode in
                    let selected = s.options.mode == mode
                    Button { s.options.mode = mode } label: {
                        VStack(spacing: 4) {
                            Image(systemName: mode.symbol).font(.system(size: 16))
                            Text(mode == .screenAndCamera ? "Screen+Cam" : mode.title).font(.caption2).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05)))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 1.5))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack {
                Toggle("Mic", isOn: $s.options.micEnabled).toggleStyle(.checkbox)
                Toggle("System audio", isOn: $s.options.systemAudioEnabled).toggleStyle(.checkbox)
            }
            .font(.callout)
            if s.options.micEnabled {
                HStack(spacing: 8) {
                    Image(systemName: "mic.fill").font(.caption).foregroundStyle(.secondary)
                    LevelMeter(level: MicMonitor.shared.level, height: 6)
                }
            }
            TextField("Recording name (optional)", text: $s.options.title)
                .textFieldStyle(.roundedBorder)
            Button {
                app.recorder.start()
            } label: {
                Label("Start Recording", systemImage: "record.circle.fill")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.large)
            if let last = app.library.recordings.first {
                Button {
                    app.selectedRecording = last.url
                    app.showMain(.library)
                } label: {
                    HStack {
                        Image(systemName: last.hasVideo ? "film" : "waveform").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(last.title).lineLimit(1).truncationMode(.middle)
                            Text("\(Fmt.listDate.string(from: last.createdAt)) · \(Fmt.duration(last.duration))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                HStack(spacing: 8) {
                    ShareMenu(recording: last)
                    if let busy = busyLabel(last.url) {
                        ProgressView().controlSize(.mini)
                        Text(busy).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    } else if last.hasNotes {
                        Button { app.selectedRecording = last.url; UserDefaults.standard.set("Notes", forKey: "libraryDetailTab"); app.showMain(.library) } label: {
                            Label("Notes", systemImage: "sparkles")
                        }
                    }
                }
                .controlSize(.small)
                SharePreparingBar(recording: last)
            }
        }
        .onAppear {
            if s.options.micEnabled { MicMonitor.shared.start(device: app.devices.microphone(for: s.options.micDeviceID)) }
        }
        .onDisappear { MicMonitor.shared.stop() }
    }

    private func busyLabel(_ url: URL) -> String? {
        if let s = app.notes.status[url], s.isActive { return s.label }
        if let s = app.transcripts.status[url], s.isActive { return s.label }
        return nil
    }
}

private struct ActiveMenuContent: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let r = app.recorder
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if r.state.isCapturing { RecordingDot(paused: r.state == .paused, size: 10) } else { ProgressView().controlSize(.mini) }
                Text(r.state.label).font(.headline).foregroundStyle(r.state == .recording ? .red : .primary)
                Spacer()
                Text(Fmt.bytes(r.fileSize)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(Fmt.clock(r.elapsed))
                .font(.system(size: 44, weight: .light, design: .rounded).monospacedDigit())
                .frame(maxWidth: .infinity)
            if let o = r.activeOptions {
                Text(o.title.isEmpty ? o.sourceSummary : "\(o.title) · \(o.sourceSummary)")
                    .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                if o.micEnabled { MeterRow(title: r.micMuted ? "Muted" : "Mic", symbol: r.micMuted ? "mic.slash.fill" : "mic.fill", level: r.micLevel) }
                if o.systemAudioEnabled { MeterRow(title: "System", symbol: "speaker.wave.2.fill", level: r.systemLevel) }
            }
            if r.micSilentFor > 20 {
                Label("Mic silent for \(Int(r.micSilentFor)) s", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
            if let w = r.warning {
                Text(w).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack { Spacer(); RecordingControlButtons(); Spacer() }
        }
    }
}

/// The floating pill.
struct FloatingControlsView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let r = app.recorder
        HStack(spacing: 10) {
            RecordingDot(paused: r.state == .paused, size: 11)
            Text(Fmt.clock(r.elapsed))
                .font(.system(.title3, design: .rounded).monospacedDigit().weight(.semibold))
                .frame(minWidth: 70, alignment: .leading)
            if let o = r.activeOptions, o.micEnabled {
                LevelMeter(level: r.micMuted ? .silent : r.micLevel, height: 5).frame(width: 46)
                pillButton(r.micMuted ? "mic.slash.fill" : "mic.fill", help: r.micMuted ? "Unmute mic" : "Mute mic",
                           tint: r.micMuted ? .orange : .primary) { r.toggleMicMute() }
            }
            pillButton(r.state == .paused ? "play.fill" : "pause.fill", help: r.state == .paused ? "Resume" : "Pause") { r.togglePause() }
            pillButton("stop.fill", help: "Stop and save", tint: .red) { r.stop() }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(Capsule().fill(.regularMaterial))
        .overlay(Capsule().strokeBorder(r.state == .paused ? Color.orange.opacity(0.6) : Color.red.opacity(0.6), lineWidth: 1.5))
        .padding(4)
        .fixedSize()
    }

    private func pillButton(_ symbol: String, help: String, tint: Color = .primary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}


struct AutomationSettings: View {
    @State private var installResult: String?
    @State private var copied: String?

    private var exe: String { Bundle.main.executableURL?.path ?? "/Applications/ClassRecorder.app/Contents/MacOS/ClassRecorder" }
    private var claudeCommand: String { "claude mcp add classrecorder -- \"\(exe)\" --cli mcp" }
    private var mcpJSON: String {
        """
        {
          "mcpServers": {
            "classrecorder": { "command": "\(exe)", "args": ["--cli", "mcp"] }
          }
        }
        """
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Let an AI assistant (Claude, ChatGPT, Codex…) or a script start recordings, stop them and edit them. Recordings started this way still show the red timer in the menu bar.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Install `classrecorder` command") {
                    let r = CLI.install()
                    installResult = (r["ok"] as? Bool) == true ? "Installed to \(r["installed"] ?? "") \(r["note"].map { "— \($0)" } ?? "")" : (r["error"] as? String)
                }
                Button("Copy Claude Code setup") { copy(claudeCommand, "Claude Code command") }
                Button("Copy MCP config") { copy(mcpJSON, "MCP config") }
            }
            if let installResult { Text(installResult).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            if let copied { Text("Copied \(copied).").font(.caption).foregroundStyle(.green) }
            Text("""
            classrecorder start --mode screen --title "Biology week 4"
            classrecorder stop
            classrecorder edit ~/Movies/ClassRecorder/Lecture.mov --remove-silence --speed 1.5
            """)
            .font(.system(.caption, design: .monospaced))
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
            .textSelection(.enabled)
        }
    }

    private func copy(_ text: String, _ what: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = what
    }
}

struct TranscriptSettings: View {
    @Environment(AppModel.self) private var app
    @State private var languages: [Locale] = []
    @State private var second: [Locale] = []

    var body: some View {
        @Bindable var s = app.settings
        WhisperSettings()
        Toggle("Transcribe every recording automatically", isOn: $s.autoTranscribe)
        Picker("Language", selection: $s.transcriptLanguage) {
            Text("Same as this Mac (\(Transcriber.displayName(Locale.current)))").tag("")
            ForEach(languages, id: \.identifier) { l in Text(Transcriber.displayName(l)).tag(l.identifier(.bcp47)) }
        }
        .task {
            languages = await Transcriber.supportedLanguages().sorted { Transcriber.displayName($0) < Transcriber.displayName($1) }
            second = await Transcriber.secondaryLanguages()
        }
        if Transcriber.usesModernEngine {
            Picker("Also listen for", selection: $s.transcriptSecondLanguage) {
                Text("Nothing else").tag("")
                ForEach(second, id: \.identifier) { l in Text(Transcriber.displayName(l)).tag(l.identifier(.bcp47)) }
            }
            Text("For quotations in another language, such as Arabic verses in an English class. They are written in their own script, never transliterated.")
                .font(.caption).foregroundStyle(.secondary)
        }
        WordFixesEditor()
        Toggle("Make class notes after each transcript", isOn: $s.autoNotes)
            .disabled(app.notes.unavailableReason != nil)
        if let why = app.notes.unavailableReason {
            Text(why).font(.caption).foregroundStyle(.orange)
        } else {
            Text("Notes are written by Apple Intelligence on this Mac: it reads the class, cleans the transcript in several passes, then writes notes with timestamps, diagrams and review questions. Nothing is uploaded.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Keeps a download going when Settings closes.
@MainActor @Observable final class WhisperInstaller {
    static let shared = WhisperInstaller()
    var installed = WhisperModel.isInstalled
    var progress: Double?
    var problem: String?
    private var task: Task<Void, Never>?

    func install() {
        guard task == nil else { return }
        progress = 0; problem = nil
        task = Task {
            do {
                try await WhisperModel.install { p in Task { @MainActor in if self.progress != nil { self.progress = p } } }
            } catch let e as URLError where e.code == .cancelled {
            } catch is CancellationError {
            } catch { problem = error.localizedDescription }
            installed = WhisperModel.isInstalled
            progress = nil; task = nil
        }
    }

    func cancel() { task?.cancel() }

    func remove() {
        do { try WhisperModel.remove() } catch { problem = error.localizedDescription }
        installed = WhisperModel.isInstalled
    }
}

struct WhisperSettings: View {
    @State private var model = WhisperInstaller.shared
    @AppStorage("whisperDisabled") private var disabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Most accurate transcripts (Whisper)").font(.headline)
                Spacer()
                if model.installed {
                    Toggle("Use Whisper", isOn: Binding(get: { !disabled }, set: { disabled = !$0 })).labelsHidden().toggleStyle(.switch)
                } else if let p = model.progress {
                    ProgressView(value: p).frame(width: 140)
                    Button("Cancel") { model.cancel() }
                } else {
                    Button("Download (\(Fmt.bytes(WhisperModel.bytes)))") { model.install() }
                }
            }
            Text("Understands accents and classes that mix English with Arabic or other languages, and spells terms like ijtihad and qiyās correctly. Runs on this Mac’s graphics chip; nothing is uploaded. A one-time download; uses about 1 GB of memory while transcribing.")
                .font(.caption).foregroundStyle(.secondary)
            if model.installed {
                Button("Remove Whisper", role: .destructive) { model.remove() }.buttonStyle(.link).font(.caption)
            }
            if let problem = model.problem { Text(problem).font(.caption).foregroundStyle(.orange) }
        }
    }
}

struct WordFixesEditor: View {
    @State private var fixes = WordFixes.all()
    @State private var heard = ""
    @State private var meant = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Word fixes").font(.headline)
            Text("Teach transcripts to spell terms they mishear, like “clios” → “qiyas”. Applied to every new transcript.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(fixes, id: \.heard) { f in
                HStack {
                    Text(f.heard).foregroundStyle(.secondary)
                    Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary)
                    Text(f.meant)
                    Spacer()
                    Button { WordFixes.remove(f.heard); fixes = WordFixes.all() } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Remove")
                }
            }
            HStack {
                TextField("Heard", text: $heard).textFieldStyle(.roundedBorder)
                Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary)
                TextField("Meant", text: $meant).textFieldStyle(.roundedBorder).onSubmit(add)
                Button("Add", action: add).disabled(heard.isEmpty || meant.isEmpty)
            }
        }
        .padding(.vertical, 4)
    }

    private func add() {
        WordFixes.set(heard, meant)
        fixes = WordFixes.all()
        heard = ""; meant = ""
    }
}
