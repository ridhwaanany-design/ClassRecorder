@preconcurrency import AVFoundation
import os

/// Reader → writer pipeline. Used to:
///  • finalize a recording (video copied untouched, mic + system audio mixed into one track), and
///  • compress / convert recordings from the library (re-encode at a chosen size and bitrate).
final class MediaTranscoder: @unchecked Sendable {
    enum VideoMode: Equatable {
        case none
        case passthrough
        /// Re-encode. `maxHeight` nil keeps the size. Bitrate is capped at the source's own
        /// bitrate so compressing never makes a file bigger.
        case reencode(maxHeight: Int?, codec: VideoCodecOption, quality: QualityOption)
    }

    enum AudioMode: Equatable {
        case none
        case passthrough
        /// Mix every audio track into one stereo AAC track.
        case mix(bitrate: Int)
    }

    struct Options: Equatable {
        var fileType: AVFileType
        var video: VideoMode
        var audio: AudioMode
    }

    enum TranscodeError: LocalizedError {
        case nothingToWrite
        case cannotAdd(String)
        case readerFailed(String)
        case writerFailed(String)
        case cancelled

        var errorDescription: String? {
            switch self {
            case .nothingToWrite: return "The file has no tracks to export."
            case .cannotAdd(let s): return "Could not set up the \(s) track for export."
            case .readerFailed(let s): return "Could not read the recording: \(s)"
            case .writerFailed(let s): return "Could not write the new file: \(s)"
            case .cancelled: return "Export cancelled."
            }
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: (cancelled: false, reader: AVAssetReader?.none, writer: AVAssetWriter?.none))

    func cancel() {
        // Only stop the reader: copyNextSampleBuffer then returns nil, every pump finishes on its
        // own, and run() cancels the writer afterwards. Cancelling the writer here would stop its
        // ready callbacks and leave the pumps waiting forever.
        let reader = state.withLock { s -> AVAssetReader? in
            s.cancelled = true
            return s.reader
        }
        reader?.cancelReading()
    }

    private var isCancelled: Bool { state.withLock { $0.cancelled } }

    /// Target encode size and bitrate for re-encoding a source of the given size and bitrate.
    static func plannedVideo(naturalSize: CGSize, sourceBitrate: Float, maxHeight: Int?,
                             codec: VideoCodecOption, quality: QualityOption) -> (width: Int, height: Int, bitrate: Int) {
        let size = VideoMath.outputSize(sourceWidth: Double(abs(naturalSize.width)), sourceHeight: Double(abs(naturalSize.height)), maxHeight: maxHeight)
        var bitrate = VideoMath.videoBitrate(width: size.width, height: size.height, fps: 30, codec: codec, quality: quality)
        if sourceBitrate > 0 { bitrate = min(bitrate, max(Int(sourceBitrate), 300_000)) }
        return (size.width, size.height, bitrate)
    }

    func run(source: URL, destination: URL, options: Options,
             progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try SafeOutput.validate(destination: destination, source: source)
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        try await run(asset: asset, destination: destination, options: options, progress: progress)
    }

    /// Works on any asset, including an edit composition. `timePitch` keeps voices natural
    /// when the composition is sped up.
    func run(asset: AVAsset, destination: URL, options: Options,
             timePitch: AVAudioTimePitchAlgorithm = .spectral,
             progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let duration = try await asset.load(.duration)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)

        try SafeOutput.validate(destination: destination, source: nil)
        let reader = try AVAssetReader(asset: asset)
        // Write next to the destination, and only move into place once complete: a failure or
        // cancel never touches whatever was at the destination.
        let finalDestination = destination
        let destination = SafeOutput.temporary(for: finalDestination)
        let writer = try AVAssetWriter(outputURL: destination, fileType: options.fileType)
        writer.shouldOptimizeForNetworkUse = options.fileType == .mp4 || options.fileType == .m4a
        state.withLock { $0.reader = reader; $0.writer = writer }

        struct Pair { let output: AVAssetReaderOutput; let input: AVAssetWriterInput; let drivesProgress: Bool }
        var pairs: [Pair] = []

        if let track = videoTracks.first, options.video != .none {
            let formats = try await track.load(.formatDescriptions)
            let transform = try await track.load(.preferredTransform)
            let output: AVAssetReaderTrackOutput
            let input: AVAssetWriterInput
            switch options.video {
            case .passthrough, .none:
                output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: formats.first)
            case let .reencode(maxHeight, codec, quality):
                let natural = try await track.load(.naturalSize)
                let rate = try await track.load(.estimatedDataRate)
                let plan = Self.plannedVideo(naturalSize: natural, sourceBitrate: rate, maxHeight: maxHeight, codec: codec, quality: quality)
                output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                ])
                var compression: [String: Any] = [
                    AVVideoAverageBitRateKey: plan.bitrate,
                    AVVideoMaxKeyFrameIntervalDurationKey: 4,
                ]
                if codec == .h264 { compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
                input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                    AVVideoCodecKey: codec.avCodec,
                    AVVideoWidthKey: plan.width,
                    AVVideoHeightKey: plan.height,
                    AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
                    AVVideoCompressionPropertiesKey: compression,
                ])
            }
            output.alwaysCopiesSampleData = false
            input.transform = transform
            input.expectsMediaDataInRealTime = false
            guard reader.canAdd(output) else { throw TranscodeError.cannotAdd("video (reader)") }
            guard writer.canAdd(input) else { throw TranscodeError.cannotAdd("video") }
            reader.add(output)
            writer.add(input)
            pairs.append(Pair(output: output, input: input, drivesProgress: true))
        }

        if !audioTracks.isEmpty, options.audio != .none {
            switch options.audio {
            case .passthrough, .none:
                for (i, track) in audioTracks.enumerated() {
                    let formats = try await track.load(.formatDescriptions)
                    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                    let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: formats.first)
                    input.expectsMediaDataInRealTime = false
                    guard reader.canAdd(output), writer.canAdd(input) else { throw TranscodeError.cannotAdd("audio \(i + 1)") }
                    reader.add(output)
                    writer.add(input)
                    pairs.append(Pair(output: output, input: input, drivesProgress: pairs.isEmpty))
                }
            case .mix(let bitrate):
                let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 32,
                    AVLinearPCMIsFloatKey: true,
                    AVLinearPCMIsNonInterleaved: false,
                    AVLinearPCMIsBigEndianKey: false,
                ])
                // Equal-weight mix; each source keeps full volume (they rarely peak together).
                let mix = AVMutableAudioMix()
                mix.inputParameters = audioTracks.map { track in
                    let p = AVMutableAudioMixInputParameters(track: track)
                    p.setVolume(1.0, at: .zero)
                    return p
                }
                output.audioMix = mix
                output.audioTimePitchAlgorithm = timePitch
                output.alwaysCopiesSampleData = false
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: bitrate,
                ])
                input.expectsMediaDataInRealTime = false
                guard reader.canAdd(output), writer.canAdd(input) else { throw TranscodeError.cannotAdd("mixed audio") }
                reader.add(output)
                writer.add(input)
                pairs.append(Pair(output: output, input: input, drivesProgress: pairs.isEmpty))
            }
        }

        guard !pairs.isEmpty else { throw TranscodeError.nothingToWrite }
        guard reader.startReading() else {
            throw TranscodeError.readerFailed(reader.error?.localizedDescription ?? "unknown")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw TranscodeError.writerFailed(writer.error?.localizedDescription ?? "unknown")
        }
        writer.startSession(atSourceTime: .zero)

        let total = max(duration.seconds, 0.001)
        let cancelledCheck: () -> Bool = { [weak self] in self?.isCancelled ?? true }

        await withTaskGroup(of: Void.self) { group in
            for (index, pair) in pairs.enumerated() {
                group.addTask {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let q = DispatchQueue(label: "transcode.\(index)")
                        var finished = false
                        var lastReported = -1.0
                        pair.input.requestMediaDataWhenReady(on: q) {
                            guard !finished else { return }
                            while pair.input.isReadyForMoreMediaData {
                                if cancelledCheck() {
                                    finished = true
                                    pair.input.markAsFinished()
                                    cont.resume(); return
                                }
                                guard let sample = pair.output.copyNextSampleBuffer() else {
                                    finished = true
                                    pair.input.markAsFinished()
                                    cont.resume(); return
                                }
                                if !pair.input.append(sample) {
                                    finished = true
                                    pair.input.markAsFinished()
                                    cont.resume(); return
                                }
                                if pair.drivesProgress, let progress {
                                    let t = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                                    let fraction = min(max(t / total, 0), 1)
                                    if fraction - lastReported >= 0.01 {
                                        lastReported = fraction
                                        progress(fraction)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        if isCancelled {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            throw TranscodeError.cancelled
        }
        if reader.status == .failed {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destination)
            throw TranscodeError.readerFailed(reader.error?.localizedDescription ?? "unknown")
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: destination)
            throw TranscodeError.writerFailed(writer.error?.localizedDescription ?? "status \(writer.status.rawValue)")
        }
        do { try SafeOutput.commit(destination, to: finalDestination) } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        progress?(1)
    }
}
