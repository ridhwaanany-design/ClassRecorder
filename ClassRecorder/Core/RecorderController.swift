import AppKit
@preconcurrency import AVFoundation

/// The recording state machine. Every button (window, menu bar, floating controls, hotkeys,
/// self-test) goes through here, so they always agree.
@MainActor @Observable
final class RecorderController {
    enum State: Equatable {
        case idle
        case preparing
        case countdown(Int)
        case recording
        case paused
        case finishing(Double)

        var isBusy: Bool { self != .idle }
        var isCapturing: Bool { self == .recording || self == .paused }
        var label: String {
            switch self {
            case .idle: return "Ready"
            case .preparing: return "Starting…"
            case .countdown(let n): return "Starting in \(n)…"
            case .recording: return "Recording"
            case .paused: return "Paused"
            case .finishing(let p): return p > 0 ? "Saving… \(Int(p * 100))%" : "Saving…"
            }
        }
    }

    private(set) var state: State = .idle
    private(set) var elapsed: Double = 0
    private(set) var micLevel = AudioUtils.Level.silent
    private(set) var systemLevel = AudioUtils.Level.silent
    private(set) var fileSize: Int64 = 0
    private(set) var activeOptions: RecordingOptions?
    private(set) var micMuted = false
    private(set) var lastSaved: URL?
    private(set) var lastStats: RecordingWriter.Stats?
    private(set) var outputDimensions: String?
    var lastError: String?
    var warning: String?
    /// Seconds of continuous mic silence while recording (shown as a warning after 20 s).
    private(set) var micSilentFor: Double = 0

    @ObservationIgnored weak var app: AppModel?
    @ObservationIgnored private var session: RecordingSession?
    @ObservationIgnored private var timeline = PauseTimeline()
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var tickCount = 0
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var countdownCancelled = false
    @ObservationIgnored private var stopRequested = false

    /// Hooks for the window layer (installed by AppDelegate).
    @ObservationIgnored var willBegin: ((RecordingOptions) -> Void)?
    @ObservationIgnored var didEnd: (() -> Void)?
    @ObservationIgnored var countdownTick: ((Int?) -> Void)?

    var isRecording: Bool { state.isCapturing }

    // MARK: Public actions

    func toggle() {
        switch state {
        case .idle: start()
        case .recording, .paused: stop()
        case .countdown, .preparing: cancelStart()
        case .finishing: break
        }
    }

    func start(with options: RecordingOptions? = nil) {
        guard state == .idle else { return }
        Task { await startRecording(options ?? app?.settings.options ?? RecordingOptions()) }
    }

    func stop() {
        Task { await stopRecording() }
    }

    func togglePause() {
        guard let session else { return }
        let now = HostClock.now
        switch state {
        case .recording:
            timeline.pause(at: now)
            session.pause(at: now)
            state = .paused
        case .paused:
            timeline.resume(at: now)
            session.resume(at: now)
            state = .recording
        default: break
        }
    }

    func toggleMicMute() {
        guard state.isCapturing, activeOptions?.micEnabled == true else { return }
        micMuted.toggle()
        session?.setMicMuted(micMuted)
    }

    func cancelStart() {
        if case .countdown = state { countdownCancelled = true }
        if state == .preparing { countdownCancelled = true }
    }

    // MARK: Start

    @discardableResult
    func startRecording(_ options: RecordingOptions) async -> Bool {
        guard state == .idle, let app else { return false }
        lastError = nil
        warning = nil
        countdownCancelled = false
        stopRequested = false
        micMuted = false
        micSilentFor = 0
        state = .preparing

        // 1. Permissions — ask for anything missing; stop with a clear message if refused.
        app.permissions.refresh()
        for kind in app.permissions.missing(for: options) {
            if !(await app.permissions.request(kind)) {
                lastError = kind == .screen
                    ? "ClassRecorder needs Screen & System Audio Recording permission. Turn it on in System Settings, then reopen the app."
                    : "ClassRecorder needs \(kind.title) permission. Turn it on in System Settings."
                state = .idle
                app.showPermissions()
                return false
            }
        }

        // 2. Sources.
        let camera = options.mode.usesCamera ? app.devices.camera(for: options.cameraDeviceID) : nil
        let mic = options.micEnabled ? app.devices.microphone(for: options.micDeviceID) : nil
        var except: [CGWindowID] = []
        if options.mode.showsCameraBubble {
            guard let camera else { return fail("No camera was found. Connect one or choose Screen mode.") }
            except = await CameraBubble.shared.show(camera: camera, size: options.bubbleSize, displayID: options.displayID)
        }
        if options.mode == .camera, let camera {
            _ = await CameraBubble.shared.show(camera: camera, size: options.bubbleSize, displayID: options.displayID, previewOnly: true)
        }

        let session = RecordingSession(options: options, folder: app.settings.recordingsFolder)
        session.onFatal = { [weak self] message in self?.handleFatal(message) }
        session.onWarning = { [weak self] message in self?.warning = message }
        session.onFinalizeProgress = { [weak self] p in
            guard let self, case .finishing = self.state else { return }
            self.state = .finishing(p)
        }
        self.session = session
        do {
            try await session.prepare(exceptWindowIDs: except, camera: camera, microphone: mic)
        } catch {
            await session.cancel()
            self.session = nil
            CameraBubble.shared.hide()
            return fail(error.localizedDescription)
        }
        activeOptions = options
        outputDimensions = session.outputDimensions.map { "\($0.width)×\($0.height)" }
        startTicker()

        // 3. Countdown (cancellable). Sources are already live so levels show during it.
        if options.countdownSeconds > 0 {
            for n in stride(from: options.countdownSeconds, to: 0, by: -1) {
                state = .countdown(n)
                countdownTick?(n)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if countdownCancelled || stopRequested { break }
            }
            countdownTick?(nil)
        }
        if countdownCancelled {
            stopTicker()
            await session.cancel()
            self.session = nil
            activeOptions = nil
            CameraBubble.shared.hide()
            state = .idle
            return false
        }

        // 4. Go.
        willBegin?(options)
        let start = session.begin()
        timeline = PauseTimeline()
        timeline.begin(at: start)
        state = .recording
        app.settings.rememberTitle(options.title)
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled, .idleDisplaySleepDisabled, .suddenTerminationDisabled],
            reason: "Recording a class")
        if stopRequested { await stopRecording() }
        return true
    }

    private func fail(_ message: String) -> Bool {
        lastError = message
        state = .idle
        activeOptions = nil
        return false
    }

    // MARK: Stop

    @discardableResult
    func stopRecording() async -> URL? {
        switch state {
        case .countdown, .preparing:
            stopRequested = true
            countdownCancelled = true
            return nil
        case .recording, .paused: break
        default: return nil
        }
        guard let session else { return nil }
        let end = HostClock.now
        timeline.stop(at: end)
        elapsed = timeline.elapsed(at: end)
        state = .finishing(0)
        didEnd?()
        CameraBubble.shared.hide()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil

        var saved: URL?
        do {
            let result = try await session.finish(at: end)
            saved = result.url
            lastSaved = result.url
            lastStats = result.stats
            if let app {
                await app.library.refreshNow()
                app.selectedRecording = result.url
                if app.settings.autoTranscribe, (app.library.recording(at: result.url)?.audioTracks ?? 0) > 0 {
                    app.transcripts.transcribe(result.url)
                }
                if app.settings.notifyWhenSaved {
                    Notifier.recordingSaved(url: result.url, duration: result.duration, size: Self.size(of: result.url))
                }
            }
        } catch {
            lastError = "Couldn't save the recording: \(error.localizedDescription)"
        }
        stopTicker()
        self.session = nil
        activeOptions = nil
        micMuted = false
        state = .idle
        return saved
    }

    private func handleFatal(_ message: String) {
        guard state.isCapturing || state == .preparing || state.isCountdown else { return }
        warning = "\(message) — what was recorded has been saved."
        stop()
    }

    // MARK: Ticker

    private func startTicker() {
        ticker?.invalidate()
        tickCount = 0
        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
        micLevel = .silent
        systemLevel = .silent
    }

    private func tick() {
        guard let session else { return }
        tickCount += 1
        let now = HostClock.now
        if state.isCapturing { elapsed = timeline.elapsed(at: now) } else if !state.isCountdown { elapsed = 0 }

        let levels = session.levels
        let wall = CACurrentMediaTime()
        micLevel = wall - levels.micAt < 0.5 ? levels.mic : .silent
        systemLevel = wall - levels.systemAt < 0.5 ? levels.system : .silent

        if state == .recording, activeOptions?.micEnabled == true, !micMuted {
            micSilentFor = micLevel.peakDB < -70 ? micSilentFor + 0.2 : 0
        } else {
            micSilentFor = 0
        }

        guard state.isCapturing else { return }
        if tickCount % 5 == 0 { fileSize = Self.size(of: session.tempURL) }
        if tickCount % 50 == 0, let free = DiskSpace.available(at: session.folder) {
            if free < 400_000_000 {
                warning = "The disk is almost full (\(Fmt.bytes(free)) left). Recording was stopped and saved."
                stop()
                return
            } else if free < 3_000_000_000 {
                warning = "Low disk space: \(Fmt.bytes(free)) left."
            }
        }
        if let minutes = activeOptions?.autoStopMinutes, minutes > 0, elapsed >= Double(minutes * 60) {
            warning = "Stopped automatically after \(Fmt.duration(Double(minutes * 60)))."
            stop()
        }
    }

    nonisolated static func size(of url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
}

extension RecorderController.State {
    var isCountdown: Bool { if case .countdown = self { return true } else { return false } }
    var isFinishing: Bool { if case .finishing = self { return true } else { return false } }
}
