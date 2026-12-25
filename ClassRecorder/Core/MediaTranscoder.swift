@preconcurrency import AVFoundation
import Metal
import MetalPerformanceShaders
import VideoToolbox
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

    private struct State {
        var cancelled = false
        var reader: AVAssetReader?
        /// Stops the parallel encoder, when that is the one running.
        var stopParallel: (@Sendable () -> Void)?
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// Turned off by tests that compare against the single-stream pipeline.
    var allowsParallel = true
    /// True when the last run's video was encoded in parallel chunks.
    private(set) var usedParallel = false
    /// Tests use this to make a chunk fail, to prove the fallback works.
    var chunkHook: (@Sendable (Int) throws -> Void)?

    func cancel() {
        // Only stop the reader: copyNextSampleBuffer then returns nil, every pump finishes on its
        // own, and run() cancels the writer afterwards. Cancelling the writer here would stop its
        // ready callbacks and leave the pumps waiting forever.
        let (reader, stop) = state.withLockUnchecked { s in
            s.cancelled = true
            return (s.reader, s.stopParallel)
        }
        reader?.cancelReading()
        stop?()
    }

    private struct Pair { let output: AVAssetReaderOutput; let input: AVAssetWriterInput; let drivesProgress: Bool }
    private static let log = Logger(subsystem: "com.ridhwaanany.classrecorder", category: "transcode")

    private var isCancelled: Bool { state.withLockUnchecked { $0.cancelled } }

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
        usedParallel = false
        if allowsParallel, case let .reencode(maxHeight, codec, quality) = options.video, let track = videoTracks.first {
            let natural = try await track.load(.naturalSize)
            let rate = try await track.load(.estimatedDataRate)
            let target = Self.plannedVideo(naturalSize: natural, sourceBitrate: rate, maxHeight: maxHeight, codec: codec, quality: quality)
            if let plan = await ChunkPlan.make(asset: asset, track: track, duration: duration) {
                var finished: URL?
                do {
                    finished = try await runParallel(asset: asset, track: track, audioTracks: audioTracks, plan: plan, target: target, codec: codec,
                                                     destination: destination, options: options, timePitch: timePitch, progress: progress)
                } catch {
                    if isCancelled { throw TranscodeError.cancelled }
                    Self.log.error("Parallel export failed, using a single stream: \(error.localizedDescription, privacy: .public)")
                }
                if let finished {
                    try SafeOutput.commit(finished, to: destination)
                    usedParallel = true
                    progress?(1)
                    return
                }
            }
        }
        let reader = try AVAssetReader(asset: asset)
        // Write next to the destination, and only move into place once complete: a failure or
        // cancel never touches whatever was at the destination.
        let finalDestination = destination
        let destination = SafeOutput.temporary(for: finalDestination)
        let writer = try AVAssetWriter(outputURL: destination, fileType: options.fileType)
        writer.shouldOptimizeForNetworkUse = options.fileType == .mp4 || options.fileType == .m4a
        state.withLockUnchecked { $0.reader = reader }
        defer { state.withLockUnchecked { $0.reader = nil } }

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
                let (output, input) = Self.mixedAudio(audioTracks, bitrate: bitrate, timePitch: timePitch)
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
            SafeOutput.discard(destination)
            throw TranscodeError.cancelled
        }
        if reader.status == .failed {
            writer.cancelWriting()
            SafeOutput.discard(destination)
            throw TranscodeError.readerFailed(reader.error?.localizedDescription ?? "unknown")
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            SafeOutput.discard(destination)
            throw TranscodeError.writerFailed(writer.error?.localizedDescription ?? "status \(writer.status.rawValue)")
        }
        try SafeOutput.commit(destination, to: finalDestination)
        progress?(1)
    }

    /// Reads every audio track mixed together, and the AAC input that stores the mix.
    private static func mixedAudio(_ tracks: [AVAssetTrack], bitrate: Int, timePitch: AVAudioTimePitchAlgorithm) -> (AVAssetReaderOutput, AVAssetWriterInput) {
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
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
        mix.inputParameters = tracks.map { track in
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
        return (output, input)
    }

    /// One AAC track that is already at or under the target bitrate gains nothing from being
    /// encoded a second time, so it is copied. Edits always go through the mixer.
    static func canCopyAudio(asset: AVAsset, tracks: [AVAssetTrack], targetBitrate: Int) async -> Bool {
        guard asset is AVURLAsset, tracks.count == 1,
              let formats = try? await tracks[0].load(.formatDescriptions), formats.count == 1,
              CMFormatDescriptionGetMediaSubType(formats[0]) == kAudioFormatMPEG4AAC,
              let channels = CMAudioFormatDescriptionGetStreamBasicDescription(formats[0])?.pointee.mChannelsPerFrame, channels <= 2,
              let rate = try? await tracks[0].load(.estimatedDataRate) else { return false }
        return rate > 0 && Int(rate) <= targetBitrate
    }

    // MARK: Parallel export

    /// Encodes the video in chunks on several threads, writes them in order as one track, and
    /// returns the finished temporary file. Throws if anything is off; the caller then falls back.
    private func runParallel(asset: AVAsset, track: AVAssetTrack, audioTracks: [AVAssetTrack], plan: ChunkPlan,
                             target: (width: Int, height: Int, bitrate: Int), codec: VideoCodecOption,
                             destination: URL, options: Options, timePitch: AVAudioTimePitchAlgorithm,
                             progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        let transform = try await track.load(.preferredTransform)
        let queue = ChunkQueue(count: plan.count, window: ChunkedVideoEncoder.workers + 2, total: plan.duration, progress: progress)
        state.withLockUnchecked { $0.stopParallel = { queue.fail(TranscodeError.cancelled) } }
        defer { state.withLockUnchecked { $0.stopParallel = nil; $0.reader = nil } }
        if isCancelled { throw TranscodeError.cancelled }

        let encoder = ChunkedVideoEncoder(asset: asset, track: track, plan: plan, width: target.width, height: target.height,
                                          bitrate: target.bitrate, codec: codec, queue: queue, hook: chunkHook)
        let workers = encoder.start()
        let temp = SafeOutput.temporary(for: destination)
        var writer: AVAssetWriter?
        do {
            // A copied track needs its format up front, so the first chunk comes before the writer.
            let first = try await queue.firstChunk()
            guard let format = first.first.flatMap({ CMSampleBufferGetFormatDescription($0.buffer) }) else { throw ChunkError.empty(0) }
            let w = try AVAssetWriter(outputURL: temp, fileType: options.fileType)
            writer = w
            w.shouldOptimizeForNetworkUse = options.fileType == .mp4
            let video = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
            video.transform = transform
            video.expectsMediaDataInRealTime = false
            video.mediaTimeScale = plan.timeScale
            guard w.canAdd(video) else { throw TranscodeError.cannotAdd("video") }
            w.add(video)

            var audio: Pair?
            if !audioTracks.isEmpty, options.audio != .none {
                let r = try AVAssetReader(asset: asset)
                let output: AVAssetReaderOutput, input: AVAssetWriterInput
                switch options.audio {
                case .mix(let bitrate):
                    if await Self.canCopyAudio(asset: asset, tracks: audioTracks, targetBitrate: bitrate) { fallthrough }
                    (output, input) = Self.mixedAudio(audioTracks, bitrate: bitrate, timePitch: timePitch)
                case .passthrough, .none:
                    guard audioTracks.count == 1 else { throw ChunkError.unsupported("several separate audio tracks") }
                    output = AVAssetReaderTrackOutput(track: audioTracks[0], outputSettings: nil)
                    input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: try await audioTracks[0].load(.formatDescriptions).first)
                    input.expectsMediaDataInRealTime = false
                }
                guard r.canAdd(output), w.canAdd(input) else { throw TranscodeError.cannotAdd("audio") }
                r.add(output)
                w.add(input)
                state.withLockUnchecked { $0.reader = r }
                guard r.startReading() else { throw TranscodeError.readerFailed(r.error?.localizedDescription ?? "unknown") }
                audio = Pair(output: output, input: input, drivesProgress: false)
            }
            guard w.startWriting() else { throw TranscodeError.writerFailed(w.error?.localizedDescription ?? "unknown") }
            w.startSession(atSourceTime: .zero)

            await withTaskGroup(of: Void.self) { group in
                group.addTask { await Self.writeChunks(from: queue, to: video, plan: plan, format: format) }
                if let audio { group.addTask { await Self.pumpAudio(audio, until: queue) } }
            }
            if let error = queue.error { throw error }
            if let r = state.withLockUnchecked({ $0.reader }), r.status == .failed {
                throw TranscodeError.readerFailed(r.error?.localizedDescription ?? "unknown")
            }
            await workers.finished()
            if isCancelled { throw TranscodeError.cancelled }
            // The reordering delay would otherwise be added to the length of the movie.
            w.endSession(atSourceTime: try await asset.load(.duration))
            await w.finishWriting()
            guard w.status == .completed else {
                throw TranscodeError.writerFailed(w.error?.localizedDescription ?? "status \(w.status.rawValue)")
            }
            if isCancelled { throw TranscodeError.cancelled }
            return temp
        } catch {
            queue.fail(error)
            await workers.finished()
            state.withLockUnchecked { $0.reader }?.cancelReading()
            if let writer, writer.status == .writing { writer.cancelWriting() }
            SafeOutput.discard(temp)
            throw error
        }
    }

    /// Appends each chunk in order, giving the whole track one continuous decode clock.
    private static func writeChunks(from queue: ChunkQueue, to input: AVAssetWriterInput, plan: ChunkPlan, format: CMFormatDescription) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            var clock = DecodeClock(timeScale: plan.timeScale)
            var chunk: [CMSampleBuffer] = []
            var index = 0, next = 0, finished = false
            func finish() { finished = true; input.markAsFinished(); cont.resume() }
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "transcode.chunks")) {
                guard !finished else { return }
                do {
                    while input.isReadyForMoreMediaData {
                        if index == chunk.count {
                            guard next < queue.count else { finish(); return }
                            let frames = try queue.take(next)
                            chunk = try clock.stamp(frames, format: format, end: next + 1 == queue.count ? plan.videoEnd : nil)
                            next += 1
                            index = 0
                            continue
                        }
                        guard input.append(chunk[index]) else { throw TranscodeError.writerFailed("video") }
                        index += 1
                    }
                } catch {
                    queue.fail(error)
                    finish()
                }
            }
        }
    }

    private static func pumpAudio(_ pair: Pair, until queue: ChunkQueue) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let q = DispatchQueue(label: "transcode.audio")
            var finished = false // only touched on q
            func finish() {
                guard !finished else { return }
                finished = true
                pair.input.markAsFinished()
                cont.resume()
            }
            // A writer that has failed never calls back, so a failure elsewhere ends this pump too.
            queue.onFailure { q.async { finish() } }
            pair.input.requestMediaDataWhenReady(on: q) {
                while !finished, pair.input.isReadyForMoreMediaData {
                    guard queue.error == nil, let sample = pair.output.copyNextSampleBuffer() else { finish(); return }
                    guard pair.input.append(sample) else {
                        queue.fail(TranscodeError.writerFailed("audio"))
                        finish()
                        return
                    }
                }
            }
        }
    }
}

private enum ChunkError: LocalizedError {
    case unsupported(String), encoder(String, OSStatus), empty(Int), join(Int), order

    var errorDescription: String? {
        switch self {
        case .unsupported(let s): return "not supported: \(s)"
        case .encoder(let s, let code): return "\(s) (\(code))"
        case .empty(let i): return "chunk \(i) has no frames"
        case .join(let i): return "chunk \(i) doesn't line up with the next one"
        case .order: return "frames out of order"
        }
    }
}

/// Where to split a video so its pieces can be encoded at the same time.
///
/// AVAssetReader has a trap here: when a time range starts in the middle of a frame, it returns that
/// frame stamped with the range's start time, although the previous range returned it too. Two kinds
/// of split avoid the duplicate:
///  • on a real sync frame's own timestamp (files). Nothing before it needs decoding, and the
///    frame before it is known, so the join can be checked.
///  • at a time no frame can have (edits, which offer no sample cursors). A frame carrying exactly
///    that time is the duplicate, and is dropped.
struct ChunkPlan {
    struct Split {
        var time: CMTime
        /// Timestamp of the frame just before the split. Nil when the split is not on a frame.
        var previousFrame: CMTime?
    }

    let splits: [Split]
    let duration: Double
    /// Where the last frame stops being shown.
    let videoEnd: CMTime
    let timeScale: CMTimeScale
    var count: Int { splits.count + 1 }

    static let chunkSeconds = 12.0
    /// Shorter videos gain nothing from being split.
    static let minimumDuration = 8.0

    /// Nil when the video should go through the single-stream pipeline instead.
    static func make(asset: AVAsset, track: AVAssetTrack, duration: CMTime) async -> ChunkPlan? {
        let seconds = duration.seconds
        guard seconds.isFinite, seconds >= minimumDuration,
              let (natural, formats, segments, scale, range) = try? await track.load(.naturalSize, .formatDescriptions, .segments, .naturalTimeScale, .timeRange),
              let hasCursors = try? await track.load(.canProvideSampleCursors),
              isPlain(formats, natural: natural) else { return nil }
        let step = max(chunkSeconds / 3, min(chunkSeconds, seconds / 4))
        let wanted = Array(stride(from: step, to: seconds - step / 2, by: step))
        let real = segments.filter { !$0.isEmpty }
        if asset is AVURLAsset, hasCursors, segments.count == 1, real.count == 1,
           real[0].timeMapping.source.duration == real[0].timeMapping.target.duration {
            let shift = real[0].timeMapping.target.start - real[0].timeMapping.source.start
            var out: [Split] = []
            for t in wanted {
                guard let split = syncSplit(track: track, near: CMTime(seconds: t, preferredTimescale: 60_000), shift: shift) else { continue }
                if split.time.seconds > max(out.last?.time.seconds ?? 0, 0) + 1 { out.append(split) }
            }
            // Very sparse sync frames leave huge chunks; those files use the other kind of split.
            if out.count * 2 >= wanted.count {
                return ChunkPlan(splits: out, duration: seconds, videoEnd: range.end, timeScale: max(scale, 600))
            }
        }
        // A prime timescale and numerator: no real frame time can be equal to this.
        let odd: CMTimeScale = 1_000_003
        let splits = wanted.map { Split(time: CMTime(value: CMTimeValue($0 * Double(odd)) | 1, timescale: odd), previousFrame: nil) }
        return splits.isEmpty ? nil : ChunkPlan(splits: splits, duration: seconds, videoEnd: range.end, timeScale: max(scale, 60_000))
    }

    /// The last sync frame at or before `time`, and the frame shown just before it.
    private static func syncSplit(track: AVAssetTrack, near time: CMTime, shift: CMTime) -> Split? {
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: time - shift) else { return nil }
        while !cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue {
            if cursor.stepInDecodeOrder(byCount: -1) != -1 { return nil }
        }
        let sync = cursor.presentationTimeStamp
        guard cursor.stepInPresentationOrder(byCount: -1) == -1 else { return nil }
        return Split(time: sync + shift, previousFrame: cursor.presentationTimeStamp + shift)
    }

    /// Standard-range video with square pixels and one format throughout.
    private static func isPlain(_ formats: [CMFormatDescription], natural: CGSize) -> Bool {
        // An edited composition lists the same format once per piece.
        guard let f = formats.first, formats.allSatisfy({ CMFormatDescriptionEqual($0, otherFormatDescription: f) }) else { return false }
        let size = CMVideoFormatDescriptionGetDimensions(f)
        guard Int(abs(natural.width)) == Int(size.width), Int(abs(natural.height)) == Int(size.height) else { return false }
        let clean = CMVideoFormatDescriptionGetCleanAperture(f, originIsAtTopLeft: true).size
        guard Int(clean.width) == Int(size.width), Int(clean.height) == Int(size.height) else { return false }
        let transfer = CMFormatDescriptionGetExtension(f, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
        return transfer != (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
            && transfer != (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
    }
}

/// A compressed frame with its true time in the output. The encoder itself runs on a clock without
/// gaps, so the buffer's own timestamps are not used.
struct EncodedFrame {
    let buffer: CMSampleBuffer
    let time: CMTime
}

/// Gives a sequence of chunks one decode clock.
///
/// With B-frames, frames are stored in a different order than they are shown, and each needs a decode
/// time that always increases and is never later than its display time. Taking the display times
/// in sorted order, delayed by the reordering depth, gives that for any frame rate. The backward pass
/// covers chunks that reorder more deeply than the first one did.
struct DecodeClock {
    let timeScale: CMTimeScale
    private var history: [CMTime] = []
    private var started = false
    private var last = CMTime.negativeInfinity

    init(timeScale: CMTimeScale) { self.timeScale = timeScale }

    /// Decode times for one chunk's display times, given in decode order.
    mutating func times(_ shown: [CMTime]) throws -> [CMTime] {
        guard !shown.isEmpty else { return [] }
        let sorted = shown.sorted()
        for i in 1..<max(sorted.count, 1) where sorted[i] <= sorted[i - 1] { throw ChunkError.order }
        if !started {
            started = true
            var depth = 0
            for (i, t) in shown.enumerated() {
                let rank = sorted.partitioningIndex { $0 >= t }
                depth = max(depth, i - rank)
            }
            let frame = sorted.count > 1 ? sorted[1] - sorted[0] : CMTime(value: 1, timescale: 30)
            history = (0..<depth).map { sorted[0] - CMTimeMultiply(frame, multiplier: Int32(depth - $0)) }
        } else if let newest = history.last, sorted[0] <= newest {
            throw ChunkError.order
        }
        let timeline = history + sorted
        let tick = CMTime(value: 1, timescale: timeScale)
        var out = Array(timeline.prefix(shown.count))
        for i in stride(from: out.count - 1, through: 0, by: -1) {
            out[i] = min(out[i], shown[i])
            if i + 1 < out.count { out[i] = min(out[i], out[i + 1] - tick) }
        }
        guard out[0] > last else { throw ChunkError.order }
        last = out[out.count - 1]
        history = Array(timeline.suffix(history.count))
        return out
    }

    /// The frames as samples ready to be written. `end` is given for the last chunk: the track is as
    /// long as its decode times add up to, so the last stored sample has to reach the end of the video.
    mutating func stamp(_ frames: [EncodedFrame], format: CMFormatDescription, end: CMTime?) throws -> [CMSampleBuffer] {
        let decode = try times(frames.map(\.time))
        return try frames.indices.map { i in
            let frame = frames[i], dts = decode[i]
            let next = i + 1 < frames.count ? decode[i + 1] : end
            guard let own = CMSampleBufferGetFormatDescription(frame.buffer), own === format || CMFormatDescriptionEqual(own, otherFormatDescription: format) else {
                throw ChunkError.unsupported("encoders disagree on the video format")
            }
            var timing = CMSampleTimingInfo(duration: next.map { $0 - dts } ?? .invalid, presentationTimeStamp: frame.time, decodeTimeStamp: dts)
            var copy: CMSampleBuffer?
            let status = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: frame.buffer, sampleTimingEntryCount: 1,
                                                               sampleTimingArray: &timing, sampleBufferOut: &copy)
            guard status == noErr, let copy else { throw ChunkError.encoder("timing", status) }
            return copy
        }
    }
}

private extension Array {
    /// Index of the first element matching `predicate`, for an array where matches are all at the end.
    func partitioningIndex(_ predicate: (Element) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if predicate(self[mid]) { high = mid } else { low = mid + 1 }
        }
        return low
    }
}

/// Hands chunk numbers to the workers and their results to the writer, in order. Workers may only run
/// a few chunks ahead of the writer, which bounds the memory used.
private final class ChunkQueue: @unchecked Sendable {
    let count: Int
    private let window: Int
    private let total: Double
    private let progress: (@Sendable (Double) -> Void)?
    private let condition = NSCondition()
    private var claimed = 0
    private var written = 0
    private var ready: [Int: [EncodedFrame]] = [:]
    private var failure: Error?
    private var failureHandlers: [() -> Void] = []
    /// Separate from `condition`: a progress callback may cancel the export, which takes that lock.
    private let progressLock = NSLock()
    private var done = 0.0
    private var reported = 0.0

    init(count: Int, window: Int, total: Double, progress: (@Sendable (Double) -> Void)?) {
        self.count = count
        self.window = window
        self.total = max(total, 0.001)
        self.progress = progress
    }

    var error: Error? { condition.withLock { failure } }

    /// The next chunk to encode, or nil when there are none left or the export has stopped.
    func claim() -> Int? {
        condition.withLock {
            while failure == nil, claimed < count, claimed >= written + window { condition.wait() }
            guard failure == nil, claimed < count else { return nil }
            claimed += 1
            return claimed - 1
        }
    }

    func put(_ index: Int, _ frames: [EncodedFrame]) {
        condition.withLock { ready[index] = frames; condition.broadcast() }
    }

    func take(_ index: Int) throws -> [EncodedFrame] {
        try condition.withLock {
            while failure == nil, ready[index] == nil { condition.wait() }
            if let failure { throw failure }
            written = index + 1
            condition.broadcast()
            return ready.removeValue(forKey: index) ?? []
        }
    }

    /// Waits for the first chunk without taking it.
    func firstChunk() async throws -> [EncodedFrame] {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                cont.resume(with: Result { try condition.withLock {
                    while failure == nil, ready[0] == nil { condition.wait() }
                    if let failure { throw failure }
                    return ready[0] ?? []
                } })
            }
        }
    }

    /// Stops everything. Only the first error is kept.
    func fail(_ error: Error) {
        let handlers = condition.withLock { () -> [() -> Void] in
            guard failure == nil else { return [] }
            failure = error
            ready.removeAll()
            condition.broadcast()
            defer { failureHandlers = [] }
            return failureHandlers
        }
        handlers.forEach { $0() }
    }

    func onFailure(_ handler: @escaping () -> Void) {
        let now = condition.withLock { () -> Bool in
            if failure == nil { failureHandlers.append(handler) }
            return failure != nil
        }
        if now { handler() }
    }

    /// Counts encoded seconds from all workers, so progress moves smoothly rather than per chunk.
    func advance(_ seconds: Double) {
        progressLock.withLock {
            done += seconds
            let fraction = min(done / total, 0.99)
            guard fraction - reported >= 0.005 else { return }
            reported = fraction
            progress?(fraction)
        }
    }
}

/// Decodes, scales and encodes chunks of one video track on a few threads.
///
/// Each thread keeps one hardware encoder for the whole export. Scaling runs on the GPU: the system's
/// own scaler handles one frame at a time and holds back everything else for 5K recordings.
private final class ChunkedVideoEncoder: @unchecked Sendable {
    /// Two keep the decoder, scaler and encoders busy. More were no faster when measured (M1 Max).
    static let workers = 2
    private static let framesInFlight = 8
    private static let framesOnGPU = 3

    struct Workers {
        let group: DispatchGroup
        func finished() async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in group.notify(queue: .global()) { c.resume() } }
        }
    }

    private let asset: AVAsset, track: AVAssetTrack, plan: ChunkPlan
    private let width: Int, height: Int, bitrate: Int
    private let codec: VideoCodecOption
    private let queue: ChunkQueue
    private let hook: (@Sendable (Int) throws -> Void)?

    init(asset: AVAsset, track: AVAssetTrack, plan: ChunkPlan, width: Int, height: Int, bitrate: Int,
         codec: VideoCodecOption, queue: ChunkQueue, hook: (@Sendable (Int) throws -> Void)?) {
        self.asset = asset; self.track = track; self.plan = plan
        self.width = width; self.height = height; self.bitrate = bitrate
        self.codec = codec; self.queue = queue; self.hook = hook
    }

    func start() -> Workers {
        let group = DispatchGroup()
        for n in 0..<min(Self.workers, plan.count) {
            group.enter()
            let thread = Thread { [self] in
                defer { group.leave() }
                do { try work() } catch { queue.fail(error) }
            }
            thread.name = "transcode.worker.\(n)"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
        return Workers(group: group)
    }

    private func work() throws {
        let session = try makeSession()
        defer { VTCompressionSessionInvalidate(session) }
        var scaler: GPUScaler?
        var clock = CMTime.zero // the encoder's own time, without the gaps between this worker's chunks
        while let index = queue.claim() {
            try hook?(index)
            try autoreleasepool { try encode(index, session: session, scaler: &scaler, clock: &clock) }
        }
    }

    private func encode(_ index: Int, session: VTCompressionSession, scaler: inout GPUScaler?, clock: inout CMTime) throws {
        let start = index == 0 ? nil : plan.splits[index - 1]
        let end = index < plan.splits.count ? plan.splits[index] : nil
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: start?.time ?? .zero, end: end?.time ?? .positiveInfinity)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw ChunkError.unsupported("reading this track") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? ChunkError.unsupported("reading this track") }
        defer { reader.cancelReading() }

        let base = clock - (start?.time ?? .zero)
        let sink = FrameSink(limit: Self.framesInFlight)
        var onGPU: [(GPUScaler.Job, CMTime)] = []
        var newest: CMTime?
        var sent = 0

        func submit(_ image: CVPixelBuffer, _ time: CMTime) throws {
            if sent == 0 { applyColor(of: image, to: session) }
            try sink.reserve()
            let options = sent == 0 ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
            let status = VTCompressionSessionEncodeFrame(session, imageBuffer: image, presentationTimeStamp: time + base, duration: .invalid,
                                                         frameProperties: options, infoFlagsOut: nil) { status, _, buffer in
                sink.receive(status, buffer, time: time)
            }
            guard status == noErr else { throw ChunkError.encoder("encoding", status) }
            sent += 1
        }
        func submitOldest() throws {
            let (job, time) = onGPU.removeFirst()
            try submit(try job.result(), time)
        }

        var more = true
        while more {
            if let error = queue.error { throw error }
            try autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { more = false; return }
                guard let image = CMSampleBufferGetImageBuffer(sample) else { return }
                let time = CMSampleBufferGetPresentationTimeStamp(sample)
                // The frame before an off-frame split comes back stamped with the split's own time.
                if let start, start.previousFrame == nil, time <= start.time { return }
                if let newest, time <= newest { throw ChunkError.order }
                queue.advance((time - (newest ?? start?.time ?? .zero)).seconds)
                newest = time
                if CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height {
                    try submit(image, time)
                } else {
                    if scaler == nil { scaler = try GPUScaler(width: width, height: height) }
                    if let scaler { onGPU.append((try scaler.scale(image), time)) }
                    if onGPU.count >= Self.framesOnGPU { try submitOldest() }
                }
            }
        }
        while !onGPU.isEmpty { try submitOldest() }
        if reader.status == .failed { throw reader.error ?? ChunkError.unsupported("reading this track") }
        let status = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        guard status == noErr else { throw ChunkError.encoder("finishing a chunk", status) }
        if let error = queue.error { throw error }

        let frames = try sink.frames(expected: sent)
        guard let newest, !frames.isEmpty else { throw ChunkError.empty(index) }
        // On-frame splits: this chunk must end with exactly the frame before the next one's first.
        if let expected = end?.previousFrame, expected != newest { throw ChunkError.join(index) }
        clock = newest + base + CMTime(value: 1, timescale: 30)
        queue.put(index, frames)
    }

    private func makeSession() throws -> VTCompressionSession {
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC,
            encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        guard status == noErr, let session = created else { throw ChunkError.encoder("no hardware encoder", status) }
        // Same settings as the single-stream pipeline. B-frames stay on: without them files came out twice the size.
        var settings: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: false,
            kVTCompressionPropertyKey_AllowFrameReordering: true,
            kVTCompressionPropertyKey_AverageBitRate: bitrate,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 4,
        ]
        if codec == .h264 { settings[kVTCompressionPropertyKey_ProfileLevel] = kVTProfileLevel_H264_High_AutoLevel }
        for (key, value) in settings {
            let status = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
            guard status == noErr else { throw ChunkError.encoder("setting \(key)", status) }
        }
        return session
    }

    /// Tags the output with the source's colours.
    private func applyColor(of image: CVPixelBuffer, to session: VTCompressionSession) {
        for (from, to) in [(kCVImageBufferColorPrimariesKey, kVTCompressionPropertyKey_ColorPrimaries),
                           (kCVImageBufferTransferFunctionKey, kVTCompressionPropertyKey_TransferFunction),
                           (kCVImageBufferYCbCrMatrixKey, kVTCompressionPropertyKey_YCbCrMatrix)] {
            if let value = CVBufferCopyAttachment(image, from, nil) { VTSessionSetProperty(session, key: to, value: value) }
        }
    }
}

/// Collects one chunk's compressed frames and limits how many the encoder holds at once.
private final class FrameSink: @unchecked Sendable {
    private let slots: DispatchSemaphore
    private let limit: Int
    private let lock = NSLock()
    private var received: [EncodedFrame] = []
    private var failed: OSStatus?

    init(limit: Int) { self.limit = limit; slots = DispatchSemaphore(value: limit) }
    deinit { for _ in 0..<limit { slots.signal() } } // a semaphore must not be freed below its starting value

    func reserve() throws {
        guard slots.wait(timeout: .now() + 20) == .success else { throw ChunkError.encoder("the encoder stopped responding", 0) }
    }

    func receive(_ status: OSStatus, _ buffer: CMSampleBuffer?, time: CMTime) {
        lock.withLock {
            if let buffer, status == noErr { received.append(EncodedFrame(buffer: buffer, time: time)) } else { failed = failed ?? status }
        }
        slots.signal()
    }

    /// All frames in decode order. Fails if the encoder dropped any.
    func frames(expected: Int) throws -> [EncodedFrame] {
        try lock.withLock {
            if let failed { throw ChunkError.encoder("the encoder dropped a frame", failed) }
            guard received.count == expected else { throw ChunkError.encoder("the encoder dropped \(expected - received.count) frames", 0) }
            return received
        }
    }
}

/// Resizes video frames on the GPU.
private final class GPUScaler {
    struct Job {
        fileprivate let image: CVPixelBuffer
        fileprivate let command: MTLCommandBuffer
        /// The textures and the source frame have to outlive the GPU's work.
        fileprivate let keep: [Any]

        func result() throws -> CVPixelBuffer {
            command.waitUntilCompleted()
            guard command.status == .completed else { throw command.error ?? ChunkError.unsupported("GPU scaling") }
            return image
        }
    }

    private let commands: MTLCommandQueue
    private let filter: MPSImageLanczosScale
    private let cache: CVMetalTextureCache
    private let pool: CVPixelBufferPool

    init(width: Int, height: Int) throws {
        var cache: CVMetalTextureCache?, pool: CVPixelBufferPool?
        guard let device = MTLCreateSystemDefaultDevice(), MPSSupportsMTLDevice(device), let commands = device.makeCommandQueue(),
              CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache,
              CVPixelBufferPoolCreate(nil, nil, [
                  kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                  kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                  kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
              ] as CFDictionary, &pool) == kCVReturnSuccess, let pool else { throw ChunkError.unsupported("GPU scaling") }
        self.commands = commands
        self.cache = cache
        self.pool = pool
        filter = MPSImageLanczosScale(device: device)
    }

    func scale(_ source: CVPixelBuffer) throws -> Job {
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard let target = made, let command = commands.makeCommandBuffer() else { throw ChunkError.unsupported("GPU scaling") }
        CVBufferPropagateAttachments(source, target)
        var keep: [Any] = [source]
        for plane in 0..<2 { // brightness, then colour
            let from = try texture(source, plane, usage: .shaderRead), to = try texture(target, plane, usage: [.shaderRead, .shaderWrite])
            guard let a = CVMetalTextureGetTexture(from), let b = CVMetalTextureGetTexture(to) else { throw ChunkError.unsupported("GPU scaling") }
            filter.encode(commandBuffer: command, sourceTexture: a, destinationTexture: b)
            keep += [from, to] as [Any]
        }
        command.commit()
        return Job(image: target, command: command, keep: keep)
    }

    private func texture(_ image: CVPixelBuffer, _ plane: Int, usage: MTLTextureUsage) throws -> CVMetalTexture {
        var texture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, image, [kCVMetalTextureUsage: usage.rawValue] as CFDictionary, plane == 0 ? .r8Unorm : .rg8Unorm,
            CVPixelBufferGetWidthOfPlane(image, plane), CVPixelBufferGetHeightOfPlane(image, plane), plane, &texture)
        guard status == kCVReturnSuccess, let texture else { throw ChunkError.encoder("GPU texture", status) }
        return texture
    }
}
