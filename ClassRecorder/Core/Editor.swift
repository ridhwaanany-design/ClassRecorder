@preconcurrency import AVFoundation

/// A non-destructive edit: which parts of the source to keep, and how fast to play them.
/// All times are seconds in the source file.
struct EditPlan: Equatable, Codable {
    struct Range: Equatable, Codable, Hashable {
        var start: Double
        var end: Double
        var duration: Double { max(0, end - start) }
        func contains(_ t: Double) -> Bool { t >= start && t < end }
    }

    private(set) var keep: [Range]
    var speed: Double = 1
    let sourceDuration: Double

    static let minimumPiece = 0.05

    init(sourceDuration: Double) {
        self.sourceDuration = max(0, sourceDuration)
        keep = [Range(start: 0, end: self.sourceDuration)]
    }

    init(sourceDuration: Double, keep: [Range], speed: Double = 1) {
        self.sourceDuration = sourceDuration
        self.keep = []
        self.speed = speed
        self.keep = normalize(keep)
    }

    var keptDuration: Double { keep.reduce(0) { $0 + $1.duration } }
    var outputDuration: Double { keptDuration / max(speed, 0.1) }
    var removedDuration: Double { max(0, sourceDuration - keptDuration) }
    var isIdentity: Bool { speed == 1 && keep.count == 1 && keep[0].start <= 0.001 && keep[0].end >= sourceDuration - 0.001 }

    /// The parts that will be removed (the gaps between kept parts).
    var removed: [Range] {
        var out: [Range] = []
        var cursor = 0.0
        for r in keep {
            if r.start > cursor + 0.0001 { out.append(Range(start: cursor, end: r.start)) }
            cursor = r.end
        }
        if cursor < sourceDuration - 0.0001 { out.append(Range(start: cursor, end: sourceDuration)) }
        return out
    }

    func isKept(_ t: Double) -> Bool { keep.contains { $0.contains(t) } }

    /// Next kept instant at or after `t` (nil if nothing is kept after it).
    func nextKept(from t: Double) -> Double? {
        if isKept(t) { return t }
        return keep.first { $0.start >= t }?.start
    }

    /// Keep only [start, end].
    mutating func trim(start: Double, end: Double) {
        let s = max(0, min(start, end)), e = min(sourceDuration, max(start, end))
        keep = normalize(keep.compactMap { r in
            let ns = max(r.start, s), ne = min(r.end, e)
            return ne > ns ? Range(start: ns, end: ne) : nil
        })
    }

    /// Remove [start, end].
    mutating func cut(start: Double, end: Double) {
        let s = min(start, end), e = max(start, end)
        var out: [Range] = []
        for r in keep {
            if e <= r.start || s >= r.end { out.append(r); continue }
            if s > r.start { out.append(Range(start: r.start, end: s)) }
            if e < r.end { out.append(Range(start: e, end: r.end)) }
        }
        keep = normalize(out)
    }

    mutating func cut(_ ranges: [Range]) {
        for r in ranges { cut(start: r.start, end: r.end) }
    }

    private func normalize(_ ranges: [Range]) -> [Range] {
        let sorted = ranges
            .map { Range(start: max(0, $0.start), end: min(sourceDuration, $0.end)) }
            .filter { $0.duration >= Self.minimumPiece }
            .sorted { $0.start < $1.start }
        var merged: [Range] = []
        for r in sorted {
            if let last = merged.last, r.start <= last.end + 0.0001 {
                merged[merged.count - 1].end = max(last.end, r.end)
            } else {
                merged.append(r)
            }
        }
        return merged
    }

    /// Source time → time in the edited output (removed parts collapse to the next kept instant).
    func outputTime(forSource t: Double) -> Double {
        var acc = 0.0
        for r in keep {
            if t >= r.end { acc += r.duration }
            else if t >= r.start { acc += t - r.start; break }
            else { break }
        }
        return acc / max(speed, 0.1)
    }
}

/// Loudness over time, used for the waveform and for finding silences.
struct AudioEnvelope: Equatable {
    /// RMS dBFS for each window.
    let levels: [Float]
    let windowSeconds: Double
    var duration: Double { Double(levels.count) * windowSeconds }

    static let empty = AudioEnvelope(levels: [], windowSeconds: 0.02)

    /// Decodes all audio tracks mixed to 16 kHz mono and measures 20 ms windows.
    /// Decoding AAC is hundreds of times faster than real time, so an hour takes seconds.
    static func analyze(_ asset: AVAsset, windowSeconds: Double = 0.02) async throws -> AudioEnvelope {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { return AudioEnvelope(levels: [], windowSeconds: windowSeconds) }
        let reader = try AVAssetReader(asset: asset)
        let sampleRate = 16_000.0
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }

        let window = max(1, Int(sampleRate * windowSeconds))
        var levels: [Float] = []
        levels.reserveCapacity(Int(try await asset.load(.duration).seconds / windowSeconds) + 16)
        var sum: Float = 0
        var count = 0
        while let sb = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            var length = 0
            var ptr: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == noErr,
                  let ptr else { continue }
            let n = length / 4
            ptr.withMemoryRebound(to: Float.self, capacity: n) { f in
                for i in 0..<n {
                    sum += f[i] * f[i]
                    count += 1
                    if count == window {
                        levels.append(AudioUtils.decibels(sqrt(sum / Float(window))))
                        sum = 0; count = 0
                    }
                }
            }
        }
        if count > window / 2 { levels.append(AudioUtils.decibels(sqrt(sum / Float(count)))) }
        if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadUnknown) }
        return AudioEnvelope(levels: levels, windowSeconds: windowSeconds)
    }

    /// Threshold a bit above the room's noise floor (10th percentile), clamped to a sane range.
    var suggestedThreshold: Float {
        let audible = levels.filter { $0 > -120 }
        guard !audible.isEmpty else { return -45 }
        let sorted = audible.sorted()
        let floor = sorted[sorted.count / 10]
        let speech = sorted[min(sorted.count - 1, sorted.count * 7 / 10)]
        // Halfway (in dB) between noise floor and typical speech, never above -25 or below -60.
        return min(-25, max(-60, floor + max(6, (speech - floor) * 0.4)))
    }

    /// Stretches quieter than `threshold` for at least `minimumSilence` seconds,
    /// shrunk by `padding` on each side so words are never clipped.
    func silences(threshold: Float, minimumSilence: Double = 0.8, padding: Double = 0.15) -> [EditPlan.Range] {
        var out: [EditPlan.Range] = []
        var runStart: Int?
        func close(_ end: Int) {
            guard let s = runStart else { return }
            let start = Double(s) * windowSeconds, stop = Double(end) * windowSeconds
            if stop - start >= minimumSilence {
                let a = start + (s == 0 ? 0 : padding)
                let b = stop - (end == levels.count ? 0 : padding)
                if b - a >= 0.1 { out.append(EditPlan.Range(start: a, end: b)) }
            }
            runStart = nil
        }
        for (i, db) in levels.enumerated() {
            if db < threshold { if runStart == nil { runStart = i } } else { close(i) }
        }
        close(levels.count)
        return out
    }

    /// Down-sampled peaks for drawing, `buckets` values in 0…1.
    func waveform(buckets: Int) -> [Float] {
        guard !levels.isEmpty, buckets > 0 else { return [] }
        let per = max(1, levels.count / buckets)
        return stride(from: 0, to: levels.count, by: per).map { i in
            let slice = levels[i..<min(levels.count, i + per)]
            let peak = slice.max() ?? -160
            return Float(min(max((peak + 60) / 60, 0), 1))
        }
    }
}

/// Renders an EditPlan to a new file.
enum EditRenderer {
    enum RenderError: LocalizedError {
        case nothingKept, exportFailed(String)
        var errorDescription: String? {
            switch self {
            case .nothingKept: return "Everything was cut — nothing left to save."
            case .exportFailed(let s): return "Saving the edit failed: \(s)"
            }
        }
    }

    static func composition(source: AVURLAsset, plan: EditPlan) async throws -> AVMutableComposition {
        guard plan.keptDuration > 0 else { throw RenderError.nothingKept }
        let comp = AVMutableComposition()
        var cursor = CMTime.zero
        for r in plan.keep {
            let range = CMTimeRange(start: CMTime(seconds: r.start, preferredTimescale: 60_000),
                                    end: CMTime(seconds: r.end, preferredTimescale: 60_000))
            try await comp.insertTimeRange(range, of: source, at: cursor)
            cursor = cursor + range.duration
        }
        if let src = try await source.loadTracks(withMediaType: .video).first,
           let dst = comp.tracks(withMediaType: .video).first {
            dst.preferredTransform = try await src.load(.preferredTransform)
        }
        if plan.speed != 1 {
            let total = CMTimeRange(start: .zero, duration: comp.duration)
            comp.scaleTimeRange(total, toDuration: CMTimeMultiplyByFloat64(comp.duration, multiplier: 1 / plan.speed))
        }
        return comp
    }

    /// Cuts only → passthrough copy (no re-encoding, seconds for an hour of video).
    /// Speed change → hardware re-encode with pitch-corrected audio.
    static func render(source url: URL, plan: EditPlan, destination: URL,
                       progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try SafeOutput.validate(destination: destination, source: url)
        let source = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let comp = try await composition(source: source, plan: plan)
        let hasVideo = !(try await source.loadTracks(withMediaType: .video)).isEmpty
        let ext = destination.pathExtension.lowercased()
        let fileType: AVFileType = ext == "mp4" ? .mp4 : (ext == "m4a" ? .m4a : .mov)
        if plan.speed == 1 {
            // Passthrough copies the compressed samples; audio-only can also go through the M4A preset.
            // Ask each preset first: setting an unsupported container raises an Objective-C exception.
            var chosen: AVAssetExportSession?
            for preset in hasVideo ? [AVAssetExportPresetPassthrough] : [AVAssetExportPresetPassthrough, AVAssetExportPresetAppleM4A] {
                if let s = AVAssetExportSession(asset: comp, presetName: preset), await s.compatibleFileTypes.contains(fileType) { chosen = s; break }
            }
            guard let session = chosen else {
                throw RenderError.exportFailed("This recording can't be saved as .\(ext). Try .\(hasVideo ? "mov" : "m4a").")
            }
            let temp = SafeOutput.temporary(for: destination)
            let monitor = Task {
                for await state in session.states(updateInterval: 0.1) {
                    if case .exporting(let p) = state { progress?(p.fractionCompleted) }
                }
            }
            defer { monitor.cancel() }
            do {
                try await session.export(to: temp, as: fileType)
                try SafeOutput.commit(temp, to: destination)
            } catch {
                try? FileManager.default.removeItem(at: temp)
                throw RenderError.exportFailed(error.localizedDescription)
            }
            progress?(1)
            return
        }

        let codec: VideoCodecOption
        if let v = try await source.loadTracks(withMediaType: .video).first,
           let f = try await v.load(.formatDescriptions).first,
           CMFormatDescriptionGetMediaSubType(f) == kCMVideoCodecType_H264 {
            codec = .h264
        } else {
            codec = .hevc
        }
        try await MediaTranscoder().run(
            asset: comp, destination: destination,
            options: .init(fileType: fileType,
                           video: hasVideo ? .reencode(maxHeight: nil, codec: codec, quality: .standard) : .none,
                           audio: .mix(bitrate: 160_000)),
            timePitch: .spectral, progress: progress)
    }
}
