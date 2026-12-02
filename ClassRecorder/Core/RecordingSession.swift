@preconcurrency import AVFoundation
import ScreenCaptureKit
import os

/// One recording, start to finish: starts the sources, writes the file, finalizes it.
/// UI state lives in `RecorderController`; this class owns the media.
final class RecordingSession: @unchecked Sendable {
    struct Result {
        let url: URL
        let duration: Double
        let stats: RecordingWriter.Stats
        let warnings: [String]
    }

    enum SessionError: LocalizedError {
        case nothingToRecord
        case noFrames
        case lowDisk(Int64)
        var errorDescription: String? {
            switch self {
            case .nothingToRecord: return "Nothing to record — turn on the microphone or system audio, or pick a video mode."
            case .noFrames: return "No video arrived from the selected source. If you just granted Screen Recording access, quit and reopen ClassRecorder."
            case .lowDisk(let free): return "Only \(Fmt.bytes(free)) free on the recordings disk. Free up some space first."
            }
        }
    }

    struct Levels { var mic = AudioUtils.Level.silent; var system = AudioUtils.Level.silent; var micAt = 0.0; var systemAt = 0.0 }

    let options: RecordingOptions
    let folder: URL
    let startedAt = Date()
    let queue = DispatchQueue(label: "com.ridhwaanany.classrecorder.media", qos: .userInteractive)
    let tempURL: URL
    private let sidecarURL: URL

    private var screen: ScreenCaptureSource?
    private var screenFilter: SCContentFilter?
    private var screenConfig: SCStreamConfiguration?
    private var streamRestarts = 0
    private var stopping = false
    private var devices: CaptureDeviceSource?
    private var writer: RecordingWriter?           // queue-only
    private var latestFrame: CVPixelBuffer?        // queue-only, before the writer exists
    private var fillTimer: DispatchSourceTimer?
    private let levelState = OSAllocatedUnfairLock(initialState: Levels())
    private let warningState = OSAllocatedUnfairLock(initialState: [String]())
    private var transcoder: MediaTranscoder?

    /// Main-thread callbacks.
    var onFatal: ((String) -> Void)?
    var onWarning: ((String) -> Void)?
    var onFinalizeProgress: ((Double) -> Void)?

    private(set) var outputDimensions: (width: Int, height: Int)?
    private(set) var cameraName: String?
    private(set) var micName: String?

    init(options: RecordingOptions, folder: URL) {
        self.options = options
        self.folder = folder
        let id = UUID().uuidString.prefix(8)
        tempURL = folder.appendingPathComponent("\(FileNaming.inProgressPrefix)\(id).mov")
        sidecarURL = folder.appendingPathComponent("\(FileNaming.inProgressPrefix)\(id).json")
    }

    var levels: Levels { levelState.withLock { $0 } }
    var warnings: [String] { warningState.withLock { $0 } }

    // MARK: Prepare

    /// Starts every source and creates the writer. Media flows (and levels update) but nothing is
    /// recorded until `begin()`.
    func prepare(exceptWindowIDs: [CGWindowID], camera: AVCaptureDevice?, microphone: AVCaptureDevice?) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let free = DiskSpace.available(at: folder), free < 1_500_000_000 { throw SessionError.lowDisk(free) }

        let videoFromScreen = options.mode.capturesScreen
        let videoFromCamera = options.mode.recordsCameraFrames
        let wantSystemAudio = options.systemAudioEnabled
        let wantMic = options.micEnabled
        guard options.mode.hasVideo || wantMic || wantSystemAudio else { throw SessionError.nothingToRecord }

        if videoFromScreen || wantSystemAudio {
            let content = try await ScreenContent.fetch()
            let filter = try ScreenContent.makeFilter(options: options, content: content, exceptWindowIDs: exceptWindowIDs)
            let config = ScreenContent.makeConfiguration(options: options, filter: filter, videoWanted: videoFromScreen)
            let source = ScreenCaptureSource(queue: queue)
            if videoFromScreen {
                source.onVideoFrame = { [weak self] pb, t in self?.handleVideo(pb, t) }
            }
            source.onSystemAudio = { [weak self] sb in self?.handleAudio(sb, .system) }
            source.onStopped = { [weak self] error in
                DispatchQueue.main.async { self?.handleStreamStopped(error) }
            }
            try await source.start(filter: filter, configuration: config)
            screen = source
            screenFilter = filter
            screenConfig = config
        }

        if wantMic || videoFromCamera {
            if videoFromCamera && camera == nil { throw CaptureDeviceSource.SourceError.noCamera }
            if wantMic && microphone == nil { throw CaptureDeviceSource.SourceError.noMicrophone }
            let source = CaptureDeviceSource(queue: queue, micChannels: 1)
            try source.configure(camera: videoFromCamera ? camera : nil, microphone: wantMic ? microphone : nil,
                                 maxHeight: options.resolution.maxHeight)
            if videoFromCamera { source.onVideoFrame = { [weak self] pb, t in self?.handleVideo(pb, t) } }
            source.onMicAudio = { [weak self] sb in self?.handleAudio(sb, .microphone) }
            source.onWarning = { [weak self] msg in self?.warn(msg) }
            await source.start()
            devices = source
            cameraName = source.cameraName
            micName = source.micName
        }

        var videoSettings: RecordingWriter.VideoSettings?
        if options.mode.hasVideo {
            let frame = try await waitForFirstFrame(timeout: 6)
            let w = CVPixelBufferGetWidth(frame) & ~1
            let h = CVPixelBufferGetHeight(frame) & ~1
            let fps = videoFromCamera ? 30 : options.frameRate
            videoSettings = .init(width: w, height: h, fps: fps, codec: options.codec.avCodec,
                                  bitrate: VideoMath.videoBitrate(width: w, height: h, fps: fps, codec: options.codec, quality: options.quality))
            outputDimensions = (w, h)
        }

        var audio: [RecordingWriter.AudioSettings] = []
        if wantMic { audio.append(.init(kind: .microphone, channels: 1, bitrate: 96_000)) }
        if wantSystemAudio { audio.append(.init(kind: .system, channels: 2, bitrate: VideoMath.audioBitratePerTrack)) }

        let writer = try RecordingWriter(url: tempURL, fileType: .mov, video: videoSettings, audio: audio, queue: queue)
        writer.onFailure = { [weak self] error in
            DispatchQueue.main.async { self?.onFatal?(error.localizedDescription) }
        }
        queue.sync {
            if let frame = self.latestFrame, let videoSettings,
               CVPixelBufferGetWidth(frame) >= videoSettings.width {
                writer.appendVideo(pixelBuffer: frame, at: HostClock.now) // primes "last frame"; not recorded yet
            }
            self.latestFrame = nil
            self.writer = writer
        }
        writeSidecar()
    }

    private func waitForFirstFrame(timeout: Double) async throws -> CVPixelBuffer {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let frame = queue.sync(execute: { latestFrame }) { return frame }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw SessionError.noFrames
    }

    private func writeSidecar() {
        struct Sidecar: Codable { let title: String; let startedAt: Date; let options: RecordingOptions }
        let data = try? JSONEncoder().encode(Sidecar(title: options.title, startedAt: startedAt, options: options))
        try? data?.write(to: sidecarURL)
    }

    // MARK: Media callbacks (queue)

    private func handleVideo(_ pb: CVPixelBuffer, _ t: CMTime) {
        if let writer { writer.appendVideo(pixelBuffer: pb, at: t) } else { latestFrame = pb }
    }

    private func handleAudio(_ sb: CMSampleBuffer, _ kind: AudioSourceKind) {
        if let level = AudioUtils.level(of: sb) {
            let now = CACurrentMediaTime()
            levelState.withLock { s in
                if kind == .microphone { s.mic = level; s.micAt = now } else { s.system = level; s.systemAt = now }
            }
        }
        writer?.appendAudio(sb, kind: kind)
    }

    private func warn(_ message: String) {
        warningState.withLock { $0.append(message) }
        DispatchQueue.main.async { self.onWarning?(message) }
    }

    // MARK: Control

    /// Starts writing. Returns the host time the recording starts at.
    func begin() -> CMTime {
        let start: CMTime = queue.sync {
            let now = HostClock.now
            writer?.begin(at: now)
            return now
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.writer?.fillIdleVideo(now: HostClock.now) }
        timer.resume()
        fillTimer = timer
        return start
    }

    func pause(at t: CMTime) { queue.async { self.writer?.pause(at: t) } }
    func resume(at t: CMTime) { queue.async { self.writer?.resume(at: t) } }

    func setMicMuted(_ muted: Bool) {
        queue.async {
            if muted { self.writer?.mutedSources.insert(.microphone) } else { self.writer?.mutedSources.remove(.microphone) }
        }
    }

    var stats: RecordingWriter.Stats { queue.sync { writer?.stats ?? .init() } }

    /// Stops the sources and throws everything away (used when Record is cancelled during the countdown).
    func cancel() async {
        fillTimer?.cancel()
        queue.sync { writer?.cancel(); writer = nil }
        await stopSources()
        try? FileManager.default.removeItem(at: tempURL)
        try? FileManager.default.removeItem(at: sidecarURL)
    }

    /// ScreenCaptureKit can drop a stream for system reasons (display sleep/wake, a GPU reset,
    /// another app grabbing exclusive capture). Reconnect and keep writing the same file; only
    /// give up when the user pressed "Stop sharing" or reconnecting keeps failing.
    private func handleStreamStopped(_ error: Error) {
        guard !stopping else { return }
        NSLog("ClassRecorder: screen stream stopped: \(error)")
        let userStopped = (error as NSError).domain == SCStreamErrorDomain && (error as NSError).code == SCStreamError.Code.userStopped.rawValue
        if userStopped || streamRestarts >= 3 {
            onFatal?(userStopped ? "Screen sharing was stopped from the menu bar" : "Screen capture stopped: \(error.localizedDescription)")
            return
        }
        streamRestarts += 1
        warn("Screen capture was interrupted (\(error.localizedDescription)) — reconnected automatically.")
        Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: 300_000_000)
                guard !self.stopping, let screen = self.screen, let f = self.screenFilter, let c = self.screenConfig else { return }
                try await screen.start(filter: f, configuration: c)
            } catch {
                await MainActor.run { self.onFatal?("Screen capture stopped and could not reconnect: \(error.localizedDescription)") }
            }
        }
    }

    private func stopSources() async {
        stopping = true
        await screen?.stop()
        screen = nil
        devices?.stop()
        devices = nil
    }

    /// Finalizes the file at `endTime`. The raw recording is never deleted unless the finished
    /// file has been verified, so a failed post-process can't lose a class.
    func finish(at endTime: CMTime) async throws -> Result {
        fillTimer?.cancel()
        let finalStats = stats
        let rawURL: URL = try await withCheckedThrowingContinuation { cont in
            queue.async {
                guard let writer = self.writer else {
                    cont.resume(throwing: RecordingWriter.WriterError.notRecording); return
                }
                writer.finish(at: endTime) { result in cont.resume(with: result) }
            }
        }
        await stopSources()
        let duration = queue.sync { writer?.timeline.elapsed(at: endTime) ?? 0 }
        let finalURL = try await finalize(rawURL: rawURL)
        try? FileManager.default.removeItem(at: sidecarURL)
        return Result(url: finalURL, duration: duration, stats: finalStats, warnings: warnings)
    }

    private func finalize(rawURL: URL) async throws -> URL {
        let hasVideo = options.mode.hasVideo
        let trackCount = options.audioTrackCount
        let mixNeeded = trackCount > 1 && options.mixAudioTracks
        let ext = hasVideo ? options.container.fileExtension : "m4a"
        let base = FileNaming.baseName(title: options.title, date: startedAt)
        let finalURL = FileNaming.uniqueURL(in: folder, base: base, ext: ext)

        let needsTranscode = mixNeeded || !hasVideo || options.container == .mp4
        guard needsTranscode else {
            try FileManager.default.moveItem(at: rawURL, to: finalURL)
            return finalURL
        }
        let transcodeOptions = MediaTranscoder.Options(
            fileType: hasVideo ? options.container.fileType : .m4a,
            video: hasVideo ? .passthrough : .none,
            audio: mixNeeded ? .mix(bitrate: VideoMath.mixedAudioBitrate) : .passthrough)
        let transcoder = MediaTranscoder()
        self.transcoder = transcoder
        do {
            try await transcoder.run(source: rawURL, destination: finalURL, options: transcodeOptions) { [weak self] p in
                DispatchQueue.main.async { self?.onFinalizeProgress?(p) }
            }
            let ok = try await Self.isPlayable(finalURL)
            guard ok else { throw MediaTranscoder.TranscodeError.writerFailed("result unreadable") }
            try? FileManager.default.removeItem(at: rawURL)
            return finalURL
        } catch {
            // Keep the raw recording; it is a valid QuickTime movie with separate audio tracks.
            try? FileManager.default.removeItem(at: finalURL)
            let fallback = FileNaming.uniqueURL(in: folder, base: base, ext: "mov")
            try FileManager.default.moveItem(at: rawURL, to: fallback)
            warn("Saved with separate audio tracks (mixing failed: \(error.localizedDescription)).")
            return fallback
        }
    }

    static func isPlayable(_ url: URL) async throws -> Bool {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        return duration.seconds > 0
    }
}

/// Finds recordings left behind by a crash or power loss and turns them into normal files.
enum RecordingRecovery {
    struct Recovered { let url: URL; let duration: Double }

    static func recoverOrphans(in folder: URL, excluding active: URL?) async -> [Recovered] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .creationDateKey], options: []) else { return [] }
        var recovered: [Recovered] = []
        for url in items where url.lastPathComponent.hasPrefix(FileNaming.inProgressPrefix) && url.pathExtension == "mov" {
            if url == active { continue }
            let sidecar = url.deletingPathExtension().appendingPathExtension("json")
            struct Sidecar: Codable { let title: String; let startedAt: Date }
            let info = (try? Data(contentsOf: sidecar)).flatMap { try? JSONDecoder().decode(Sidecar.self, from: $0) }
            let duration = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
            if duration.isFinite, duration > 0.5 {
                let created = info?.startedAt ?? ((try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date())
                let title = (info?.title.isEmpty == false ? info!.title + " " : "") + "(Recovered)"
                let dest = FileNaming.uniqueURL(in: folder, base: FileNaming.baseName(title: title, date: created), ext: "mov")
                if (try? fm.moveItem(at: url, to: dest)) != nil {
                    recovered.append(Recovered(url: dest, duration: duration))
                }
            } else {
                try? fm.removeItem(at: url)
            }
            try? fm.removeItem(at: sidecar)
        }
        // Sidecars without a movie are useless.
        for url in items where url.lastPathComponent.hasPrefix(FileNaming.inProgressPrefix) && url.pathExtension == "json" {
            let movie = url.deletingPathExtension().appendingPathExtension("mov")
            if !fm.fileExists(atPath: movie.path) { try? fm.removeItem(at: url) }
        }
        return recovered
    }
}
