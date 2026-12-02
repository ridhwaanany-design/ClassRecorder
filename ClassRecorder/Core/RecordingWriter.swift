@preconcurrency import AVFoundation
import CoreMedia
import VideoToolbox

enum AudioSourceKind: String, CaseIterable, Codable {
    case microphone, system
}

/// Writes live video frames and audio buffers into a crash-safe QuickTime movie.
///
/// Threading: every method except `init` must run on `queue`. Capture sources deliver
/// straight onto that queue, so there is no locking on the hot path.
final class RecordingWriter {
    struct VideoSettings: Equatable {
        var width: Int
        var height: Int
        var fps: Int
        var codec: AVVideoCodecType
        var bitrate: Int
    }

    struct AudioSettings: Equatable {
        var kind: AudioSourceKind
        var channels: Int
        var sampleRate: Double = 48_000
        var bitrate: Int = VideoMath.audioBitratePerTrack
    }

    struct Stats: Equatable {
        var videoFrames = 0
        var repeatedFrames = 0
        var droppedVideoFrames = 0
        var audioBuffers: [AudioSourceKind: Int] = [:]
        var droppedAudioBuffers = 0
    }

    enum WriterError: LocalizedError {
        case cannotAddInput(String)
        case cannotStart(String)
        case failed(String)
        case notRecording

        var errorDescription: String? {
            switch self {
            case .cannotAddInput(let s): return "Could not set up the \(s) track."
            case .cannotStart(let s): return "Could not start writing the file: \(s)"
            case .failed(let s): return "Writing the recording failed: \(s)"
            case .notRecording: return "The recording never started."
            }
        }
    }

    let queue: DispatchQueue
    let url: URL
    let videoSettings: VideoSettings?
    private let writer: AVAssetWriter
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInputs: [AudioSourceKind: AVAssetWriterInput] = [:]

    private(set) var timeline = PauseTimeline()
    private(set) var stats = Stats()
    private var finishing = false
    private var failureReported = false

    private var lastPixelBuffer: CVPixelBuffer?
    private var lastFrameSourceTime: CMTime = .invalid
    private var lastVideoOutputTime: CMTime = .invalid

    /// Sources in this set are written as silence (keeps the track continuous).
    var mutedSources: Set<AudioSourceKind> = []
    /// Called once, on `queue`, if the underlying writer fails mid-recording.
    var onFailure: ((Error) -> Void)?

    /// - Parameter fragmentInterval: how often a playable fragment is flushed to disk.
    ///   If the app is killed, everything up to the last fragment survives.
    init(url: URL, fileType: AVFileType = .mov, video: VideoSettings?, audio: [AudioSettings],
         queue: DispatchQueue, realTime: Bool = true, fragmentInterval: Double = 4) throws {
        self.url = url
        self.queue = queue
        self.videoSettings = video
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        writer.shouldOptimizeForNetworkUse = false
        if fileType == .mov, fragmentInterval > 0 {
            writer.movieFragmentInterval = CMTime(seconds: fragmentInterval, preferredTimescale: 600)
        }

        if let v = video {
            var compression: [String: Any] = [
                AVVideoAverageBitRateKey: v.bitrate,
                AVVideoExpectedSourceFrameRateKey: v.fps,
                AVVideoMaxKeyFrameIntervalKey: max(v.fps * 2, 2),
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
                AVVideoAllowFrameReorderingKey: false,
            ]
            if v.codec == .h264 {
                compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
                compression[AVVideoH264EntropyModeKey] = AVVideoH264EntropyModeCABAC
            } else if v.codec == .hevc {
                compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main_AutoLevel as String
            }
            let settings: [String: Any] = [
                AVVideoCodecKey: v.codec,
                AVVideoWidthKey: v.width,
                AVVideoHeightKey: v.height,
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
                ],
                AVVideoCompressionPropertiesKey: compression,
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = realTime
            input.mediaTimeScale = 60_000
            guard writer.canAdd(input) else { throw WriterError.cannotAddInput("video") }
            writer.add(input)
            videoInput = input
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        }

        for a in audio {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: a.sampleRate,
                AVNumberOfChannelsKey: a.channels,
                AVEncoderBitRateKey: a.bitrate,
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            input.expectsMediaDataInRealTime = realTime
            guard writer.canAdd(input) else { throw WriterError.cannotAddInput(a.kind.rawValue) }
            writer.add(input)
            audioInputs[a.kind] = input
        }

        guard writer.startWriting() else {
            throw WriterError.cannotStart(writer.error?.localizedDescription ?? "unknown error")
        }
    }

    var hasVideo: Bool { videoInput != nil }
    var audioKinds: [AudioSourceKind] { AudioSourceKind.allCases.filter { audioInputs[$0] != nil } }
    var isRecording: Bool { timeline.hasStarted && !timeline.isStopped && !finishing }

    /// The most recent frame seen, recorded or not (used to size the writer and to show a frame at t=0).
    var latestPixelBuffer: CVPixelBuffer? { lastPixelBuffer }

    // MARK: Control (on queue)

    func begin(at time: CMTime) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !timeline.hasStarted else { return }
        timeline.begin(at: time)
        writer.startSession(atSourceTime: time)
        // Sources were warmed up before Record; put the current frame at t=0 so the
        // video never opens on black, even when the screen is static.
        if let pb = lastPixelBuffer { appendPixel(pb, outputTime: time, repeated: true) }
    }

    func pause(at time: CMTime) {
        dispatchPrecondition(condition: .onQueue(queue))
        timeline.pause(at: time)
    }

    func resume(at time: CMTime) {
        dispatchPrecondition(condition: .onQueue(queue))
        timeline.resume(at: time)
    }

    /// Ends the session at `time` and finalizes the file. Completion runs on an arbitrary queue.
    func finish(at time: CMTime, completion: @escaping (Result<URL, Error>) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard timeline.hasStarted, !finishing else {
            if !timeline.hasStarted { writer.cancelWriting() }
            completion(.failure(WriterError.notRecording))
            return
        }
        timeline.stop(at: time)
        finishing = true
        guard let endOut = timeline.outputTime(for: timeline.end) else {
            completion(.failure(WriterError.notRecording)); return
        }
        // Hold the last frame until the very end so video and audio durations match.
        if let pb = lastPixelBuffer, let input = videoInput {
            if !lastVideoOutputTime.isValid || endOut > lastVideoOutputTime {
                if input.isReadyForMoreMediaData { adaptor?.append(pb, withPresentationTime: endOut) }
            }
        }
        videoInput?.markAsFinished()
        audioInputs.values.forEach { $0.markAsFinished() }
        writer.endSession(atSourceTime: endOut)
        let writer = self.writer
        let url = self.url
        writer.finishWriting {
            if writer.status == .completed {
                completion(.success(url))
            } else {
                completion(.failure(WriterError.failed(writer.error?.localizedDescription ?? "status \(writer.status.rawValue)")))
            }
        }
    }

    func cancel() {
        dispatchPrecondition(condition: .onQueue(queue))
        finishing = true
        writer.cancelWriting()
    }

    // MARK: Media (on queue)

    func appendVideo(pixelBuffer: CVPixelBuffer, at sourceTime: CMTime) {
        dispatchPrecondition(condition: .onQueue(queue))
        lastPixelBuffer = pixelBuffer
        lastFrameSourceTime = sourceTime
        guard isRecording, let out = timeline.outputTime(for: sourceTime) else { return }
        appendPixel(pixelBuffer, outputTime: out, repeated: false)
    }

    /// Called ~twice a second. When the screen is idle ScreenCaptureKit sends no frames;
    /// re-append the last frame so the file keeps keyframes and stays seekable.
    func fillIdleVideo(now: CMTime) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard isRecording, !timeline.isPaused, let pb = lastPixelBuffer else { return }
        guard lastFrameSourceTime.isValid, (now - lastFrameSourceTime).seconds > 1.0 else { return }
        // Stamp slightly in the past so a real frame that is still in flight is not rejected.
        let stamp = now - CMTime(value: 1, timescale: 5)
        guard let out = timeline.outputTime(for: stamp) else { return }
        if appendPixel(pb, outputTime: out, repeated: true) { lastFrameSourceTime = stamp }
    }

    @discardableResult
    private func appendPixel(_ pb: CVPixelBuffer, outputTime: CMTime, repeated: Bool) -> Bool {
        guard let input = videoInput, let adaptor else { return false }
        if lastVideoOutputTime.isValid && outputTime <= lastVideoOutputTime {
            return false // out of order or duplicate timestamp: never feed the encoder that
        }
        guard input.isReadyForMoreMediaData else {
            stats.droppedVideoFrames += 1
            return false
        }
        if adaptor.append(pb, withPresentationTime: outputTime) {
            lastVideoOutputTime = outputTime
            if repeated { stats.repeatedFrames += 1 } else { stats.videoFrames += 1 }
            return true
        }
        stats.droppedVideoFrames += 1
        reportFailureIfNeeded()
        return false
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer, kind: AudioSourceKind) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard isRecording, let input = audioInputs[kind] else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard let offset = timeline.offset(for: pts) else { return }
        var buffer = sampleBuffer
        if mutedSources.contains(kind), let silent = AudioUtils.silentCopy(of: buffer) { buffer = silent }
        guard let timed = AudioUtils.retimed(buffer, by: offset) else { return }
        guard input.isReadyForMoreMediaData else {
            stats.droppedAudioBuffers += 1
            return
        }
        if input.append(timed) {
            stats.audioBuffers[kind, default: 0] += 1
        } else {
            stats.droppedAudioBuffers += 1
            reportFailureIfNeeded()
        }
    }

    private func reportFailureIfNeeded() {
        guard writer.status == .failed, !failureReported else { return }
        failureReported = true
        onFailure?(WriterError.failed(writer.error?.localizedDescription ?? "unknown"))
    }
}
