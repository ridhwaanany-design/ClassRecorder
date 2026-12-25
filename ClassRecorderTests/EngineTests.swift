@preconcurrency import AVFoundation
import XCTest
import os
@testable import ClassRecorder

final class PauseTimelineTests: XCTestCase {
    func t(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 600_000) }

    func testNoPauseIsIdentity() {
        var tl = PauseTimeline()
        tl.begin(at: t(100))
        XCTAssertEqual(tl.outputTime(for: t(105))?.seconds ?? -1, 105, accuracy: 1e-6)
        XCTAssertNil(tl.outputTime(for: t(99.9)), "before start is dropped")
        XCTAssertEqual(tl.elapsed(at: t(103.5)), 3.5, accuracy: 1e-6)
    }

    func testPauseRemovesGap() {
        var tl = PauseTimeline()
        tl.begin(at: t(100))
        tl.pause(at: t(102))
        XCTAssertNil(tl.outputTime(for: t(102.5)), "inside open pause")
        XCTAssertEqual(tl.outputTime(for: t(101.99))?.seconds ?? -1, 101.99, accuracy: 1e-6, "late delivery of a pre-pause buffer still counts")
        XCTAssertEqual(tl.elapsed(at: t(110)), 2, accuracy: 1e-6, "timer frozen while paused")
        tl.resume(at: t(105))
        XCTAssertNil(tl.outputTime(for: t(104)), "inside closed pause")
        XCTAssertEqual(tl.outputTime(for: t(106))?.seconds ?? -1, 103, accuracy: 1e-6)
        XCTAssertEqual(tl.elapsed(at: t(106)), 3, accuracy: 1e-6)
    }

    func testMultiplePausesAndStop() {
        var tl = PauseTimeline()
        tl.begin(at: t(0))
        tl.pause(at: t(1)); tl.resume(at: t(2))
        tl.pause(at: t(3)); tl.resume(at: t(5))
        XCTAssertEqual(tl.outputTime(for: t(6))?.seconds ?? -1, 3, accuracy: 1e-6)
        tl.stop(at: t(7))
        XCTAssertEqual(tl.elapsed(at: t(100)), 4, accuracy: 1e-6)
        XCTAssertNil(tl.outputTime(for: t(7.01)), "after stop dropped")
        XCTAssertNotNil(tl.outputTime(for: t(7)), "the end instant itself is kept")
    }

    func testStopWhilePausedEndsAtPause() {
        var tl = PauseTimeline()
        tl.begin(at: t(10))
        tl.pause(at: t(14))
        tl.stop(at: t(20))
        XCTAssertEqual(tl.elapsed(at: t(30)), 4, accuracy: 1e-6)
        XCTAssertEqual(tl.end.seconds, 14, accuracy: 1e-6)
        XCTAssertEqual(tl.outputTime(for: tl.end)?.seconds ?? -1, 14, accuracy: 1e-6)
    }

    func testDoubleCallsAreIgnored() {
        var tl = PauseTimeline()
        tl.pause(at: t(1)) // before begin: ignored
        XCTAssertFalse(tl.isPaused)
        tl.begin(at: t(0))
        tl.pause(at: t(1)); tl.pause(at: t(2))
        tl.resume(at: t(3)); tl.resume(at: t(4))
        XCTAssertEqual(tl.totalPaused.seconds, 2, accuracy: 1e-6)
    }
}

final class MathAndFormattingTests: XCTestCase {
    func testOutputSizeCapsAndKeepsAspect() {
        let s = VideoMath.outputSize(sourceWidth: 3456, sourceHeight: 2234, maxHeight: 1080)
        XCTAssertEqual(s.height, 1080)
        XCTAssertEqual(s.width, 1670)
        XCTAssertEqual(s.width % 2, 0)
        let native = VideoMath.outputSize(sourceWidth: 3456, sourceHeight: 2234, maxHeight: nil)
        XCTAssertEqual(native.width, 3456); XCTAssertEqual(native.height, 2234)
        let noUpscale = VideoMath.outputSize(sourceWidth: 1280, sourceHeight: 720, maxHeight: 1440)
        XCTAssertEqual(noUpscale.height, 720)
        let odd = VideoMath.outputSize(sourceWidth: 1001, sourceHeight: 777, maxHeight: nil)
        XCTAssertEqual(odd.width % 2, 0); XCTAssertEqual(odd.height % 2, 0)
    }

    func testBitrateOrdering() {
        let high = VideoMath.videoBitrate(width: 1920, height: 1080, fps: 30, codec: .h264, quality: .high)
        let std = VideoMath.videoBitrate(width: 1920, height: 1080, fps: 30, codec: .h264, quality: .standard)
        let hevc = VideoMath.videoBitrate(width: 1920, height: 1080, fps: 30, codec: .hevc, quality: .standard)
        XCTAssertGreaterThan(high, std)
        XCTAssertLessThan(hevc, std)
        XCTAssertGreaterThanOrEqual(VideoMath.videoBitrate(width: 2, height: 2, fps: 1, codec: .hevc, quality: .compact), 600_000)
        XCTAssertLessThanOrEqual(VideoMath.videoBitrate(width: 8000, height: 8000, fps: 60, codec: .h264, quality: .high), 80_000_000)
    }

    func testClockAndDuration() {
        XCTAssertEqual(Fmt.clock(0), "00:00")
        XCTAssertEqual(Fmt.clock(75.9), "01:15")
        XCTAssertEqual(Fmt.clock(3725), "1:02:05")
        XCTAssertEqual(Fmt.duration(3725), "1h 2m")
        XCTAssertEqual(Fmt.duration(75), "1m 15s")
        XCTAssertEqual(Fmt.duration(9), "9s")
        XCTAssertEqual(Fmt.clock(.nan), "00:00")
    }

    func testSanitizeFilename() {
        XCTAssertEqual(Fmt.sanitizeFilename("  Usul: Lesson 3/4  "), "Usul- Lesson 3-4")
        XCTAssertEqual(Fmt.sanitizeFilename("...hidden"), "hidden")
        XCTAssertEqual(Fmt.sanitizeFilename(String(repeating: "a", count: 300)).count, 120)
        XCTAssertEqual(Fmt.sanitizeFilename("line\nbreak"), "line-break")
    }

    func testUniqueURL() throws {
        let dir = TestMedia.tempDir("unique")
        let a = FileNaming.uniqueURL(in: dir, base: "Class", ext: "mov")
        XCTAssertEqual(a.lastPathComponent, "Class.mov")
        try Data().write(to: a)
        XCTAssertEqual(FileNaming.uniqueURL(in: dir, base: "Class", ext: "mov").lastPathComponent, "Class 2.mov")
    }

    func testOptionsDecodeToleratesMissingAndUnknownKeys() throws {
        let json = #"{"mode":"camera","frameRate":60,"futureKey":true,"codec":"nonsense"}"#.data(using: .utf8)!
        let o = try JSONDecoder().decode(RecordingOptions.self, from: json)
        XCTAssertEqual(o.mode, .camera)
        XCTAssertEqual(o.frameRate, 60)
        XCTAssertEqual(o.codec, .hevc, "bad value falls back to default")
        XCTAssertTrue(o.micEnabled)
        let round = try JSONDecoder().decode(RecordingOptions.self, from: JSONEncoder().encode(o))
        XCTAssertEqual(round, o)
    }

    func testPermissionNeeds() {
        var o = RecordingOptions()
        o.mode = .audioOnly; o.systemAudioEnabled = false; o.micEnabled = true
        XCTAssertFalse(o.needsScreenPermission)
        o.systemAudioEnabled = true
        XCTAssertTrue(o.needsScreenPermission, "system audio comes through ScreenCaptureKit")
        o.mode = .camera
        XCTAssertTrue(o.needsCameraPermission)
    }

    func testAudioLevelOfKnownSine() {
        let sb = TestMedia.audioBuffer(frames: 4800, channels: 2, sampleRate: 48_000, frequency: 1000, amplitude: 0.5, startFrame: 0, pts: .zero)
        let level = AudioUtils.level(of: sb)!
        XCTAssertEqual(level.peakDB, -6.02, accuracy: 0.2)
        XCTAssertEqual(level.rmsDB, -9.03, accuracy: 0.3)
        let silent = AudioUtils.level(of: AudioUtils.silentCopy(of: sb)!)!
        XCTAssertEqual(silent.peakDB, -160)
        let shifted = AudioUtils.retimed(sb, by: CMTime(seconds: 2, preferredTimescale: 600))!
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(shifted).seconds, -2, accuracy: 1e-6)
    }
}

final class RecordingWriterTests: XCTestCase {
    func t(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 600_000) }

    private func makeWriter(_ url: URL, video: Bool = true, mic: Bool = true, system: Bool = true, fragment: Double = 4) throws -> RecordingWriter {
        var audio: [RecordingWriter.AudioSettings] = []
        if mic { audio.append(.init(kind: .microphone, channels: 1, bitrate: 96_000)) }
        if system { audio.append(.init(kind: .system, channels: 2)) }
        return try RecordingWriter(
            url: url, fileType: .mov,
            video: video ? .init(width: 640, height: 360, fps: 30, codec: .hevc, bitrate: 1_500_000) : nil,
            audio: audio, queue: DispatchQueue(label: "test.writer"), realTime: true, fragmentInterval: fragment)
    }

    /// 6 s of media with a 1 s pause and the mic muted for the last 1.5 s.
    func testPauseResumeMuteProducesCorrectFile() async throws {
        let dir = TestMedia.tempDir("writer")
        let writer = try makeWriter(dir.appendingPathComponent("out.mov"))
        var began = false, paused = false, resumed = false, muted = false
        TestMedia.feed(writer: writer, start: 1000, seconds: 6) { time in
            if !began { writer.begin(at: self.t(1000)); began = true }
            if !paused && time >= 1002 { writer.pause(at: self.t(1002)); paused = true }
            if !resumed && time >= 1003 { writer.resume(at: self.t(1003)); resumed = true }
            if !muted && time >= 1004.5 { writer.mutedSources.insert(.microphone); muted = true }
        }
        let stats = writer.queue.sync { writer.stats }
        let url = try TestMedia.finish(writer, at: 1006)
        XCTAssertEqual(stats.droppedVideoFrames, 0)
        XCTAssertEqual(stats.droppedAudioBuffers, 0)

        let probe = await MediaProbe.inspect(url)
        XCTAssertEqual(probe.duration, 5.0, accuracy: 0.1, "6 s minus the 1 s pause")
        XCTAssertEqual(probe.videoDuration, 5.0, accuracy: 0.1)
        XCTAssertEqual(probe.audioTracks, 2)
        XCTAssertEqual(probe.codec, "HEVC")
        XCTAssertEqual(probe.width, 640)
        XCTAssertEqual(probe.frameCount, 150, accuracy: 3, "30 fps × 5 s (+ primed/end frames)")

        let early = try await TestMedia.channelPeaks(url, track: 0, from: 0.5, to: 1.5)
        XCTAssertGreaterThan(early[0], -10, "mic tone present before mute")
        let late = try await TestMedia.channelPeaks(url, track: 0, from: 4.0, to: 4.8)
        XCTAssertLessThan(late[0], -90, "mic silent after mute")
        let sys = try await TestMedia.channelPeaks(url, track: 1, from: 4.0, to: 4.8)
        XCTAssertGreaterThan(sys[0], -16, "system audio unaffected by mic mute")
    }

    /// The first frame is shown from t=0 and the last frame is held until the end,
    /// even when the screen was static (no new frames) for most of the recording.
    func testStaticScreenStillSpansWholeRecording() async throws {
        let dir = TestMedia.tempDir("static")
        let writer = try makeWriter(dir.appendingPathComponent("static.mov"), mic: false, system: false)
        writer.queue.sync {
            // Warm-up frame arrives before Record is pressed.
            writer.appendVideo(pixelBuffer: TestMedia.pixelBuffer(width: 640, height: 360, luma: 60), at: t(499.5))
            writer.begin(at: t(500))
        }
        // Idle filler, as the 0.5 s timer would do (spaced out like the real timer).
        for i in 1...8 {
            usleep(30_000)
            writer.queue.sync { writer.fillIdleVideo(now: t(500 + Double(i) * 0.5)) }
        }
        let stats = writer.queue.sync { writer.stats }
        let url = try TestMedia.finish(writer, at: 504.2)
        let probe = await MediaProbe.inspect(url)
        XCTAssertEqual(probe.duration, 4.2, accuracy: 0.05)
        XCTAssertEqual(probe.videoDuration, 4.2, accuracy: 0.05)
        XCTAssertGreaterThanOrEqual(stats.repeatedFrames, 4, "filler kept adding keyframes")
    }

    func testFinishWithoutBeginFailsCleanly() throws {
        let dir = TestMedia.tempDir("nobegin")
        let writer = try makeWriter(dir.appendingPathComponent("x.mov"))
        XCTAssertThrowsError(try TestMedia.finish(writer, at: 10))
    }

    /// Simulates a crash: write 5 s, never call finish. The fragments already on disk must play.
    func testUnfinishedFileIsRecoverable() async throws {
        let dir = TestMedia.tempDir("crash")
        let raw = dir.appendingPathComponent("\(FileNaming.inProgressPrefix)abc.mov")
        let writer = try makeWriter(raw, fragment: 1)
        var began = false
        TestMedia.feed(writer: writer, start: 50, seconds: 5) { _ in
            if !began { writer.begin(at: self.t(50)); began = true }
        }
        try await Task.sleep(nanoseconds: 1_500_000_000) // let the last fragment flush
        let snapshot = dir.appendingPathComponent("\(FileNaming.inProgressPrefix)snapshot.mov")
        try FileManager.default.copyItem(at: raw, to: snapshot)
        writer.queue.sync { writer.cancel() }
        try? FileManager.default.removeItem(at: raw)

        let recovered = await RecordingRecovery.recoverOrphans(in: dir, excluding: nil)
        XCTAssertEqual(recovered.count, 1)
        let r = try XCTUnwrap(recovered.first)
        XCTAssertGreaterThan(r.duration, 2.5, "most of the 5 s survived")
        XCTAssertTrue(r.url.lastPathComponent.contains("(Recovered)"))
        let probe = await MediaProbe.inspect(r.url)
        XCTAssertEqual(probe.videoTracks, 1)
        XCTAssertGreaterThan(probe.frameCount, 60)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(FileNaming.inProgressPrefix) }
        XCTAssertTrue(leftovers.isEmpty)
    }
}

final class TranscoderTests: XCTestCase {
    private static var sourceURL: URL!

    /// One 4 s source with video + mono mic + stereo system, shared by the tests.
    private func source() throws -> URL {
        if let u = Self.sourceURL, FileManager.default.fileExists(atPath: u.path) { return u }
        let dir = TestMedia.tempDir("transcode-src")
        let writer = try RecordingWriter(
            url: dir.appendingPathComponent("src.mov"), fileType: .mov,
            video: .init(width: 1280, height: 720, fps: 30, codec: .h264, bitrate: 6_000_000),
            audio: [.init(kind: .microphone, channels: 1, bitrate: 96_000), .init(kind: .system, channels: 2)],
            queue: DispatchQueue(label: "src"), realTime: true)
        var began = false
        TestMedia.feed(writer: writer, start: 10, seconds: 4, width: 1280, height: 720) { _ in
            if !began { writer.begin(at: CMTime(seconds: 10, preferredTimescale: 600_000)); began = true }
        }
        Self.sourceURL = try TestMedia.finish(writer, at: 14)
        return Self.sourceURL
    }

    func testMixMonoMicAndStereoSystemIntoOneStereoTrack() async throws {
        let src = try source()
        let dest = TestMedia.tempDir("mix").appendingPathComponent("mixed.mov")
        try await MediaTranscoder().run(source: src, destination: dest,
                                        options: .init(fileType: .mov, video: .passthrough, audio: .mix(bitrate: 192_000)))
        let p = await MediaProbe.inspect(dest)
        XCTAssertEqual(p.audioTracks, 1)
        XCTAssertEqual(p.videoTracks, 1)
        XCTAssertEqual(p.codec, "H.264", "video copied, not re-encoded")
        XCTAssertEqual(p.duration, 4, accuracy: 0.1)
        let peaks = try await TestMedia.channelPeaks(dest)
        XCTAssertEqual(peaks.count, 2)
        XCTAssertGreaterThan(peaks[0], -8, "left has mic + system")
        XCTAssertGreaterThan(peaks[1], -8, "right has mic + system (mono mic is not left-only)")
    }

    func testReencodeTo540pH264MP4IsSmaller() async throws {
        let src = try source()
        let dest = TestMedia.tempDir("small").appendingPathComponent("small.mp4")
        var progressValues: [Double] = []
        let lock = NSLock()
        try await MediaTranscoder().run(source: src, destination: dest,
                                        options: .init(fileType: .mp4, video: .reencode(maxHeight: 540, codec: .h264, quality: .compact),
                                                       audio: .mix(bitrate: 128_000))) { p in lock.lock(); progressValues.append(p); lock.unlock() }
        let p = await MediaProbe.inspect(dest)
        XCTAssertEqual(p.height, 540)
        XCTAssertEqual(p.width, 960)
        XCTAssertEqual(p.audioTracks, 1)
        XCTAssertLessThan(RecorderController.size(of: dest), RecorderController.size(of: src))
        XCTAssertEqual(progressValues.last ?? 0, 1, accuracy: 0.001)
    }

    func testAudioOnlyM4A() async throws {
        let src = try source()
        let dest = TestMedia.tempDir("m4a").appendingPathComponent("a.m4a")
        try await MediaTranscoder().run(source: src, destination: dest, options: .init(fileType: .m4a, video: .none, audio: .mix(bitrate: 128_000)))
        let p = await MediaProbe.inspect(dest)
        XCTAssertEqual(p.videoTracks, 0)
        XCTAssertEqual(p.audioTracks, 1)
        XCTAssertEqual(p.duration, 4, accuracy: 0.15)
    }

    func testCancelRemovesPartialFile() async throws {
        let src = try source()
        let dest = TestMedia.tempDir("cancel").appendingPathComponent("c.mov")
        let t = MediaTranscoder()
        t.cancel() // cancelled before the first sample is copied
        do {
            try await t.run(source: src, destination: dest, options: .init(fileType: .mov, video: .reencode(maxHeight: 720, codec: .hevc, quality: .high), audio: .passthrough))
            XCTFail("should throw")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
        }
    }

    func testExportPlanNeverExceedsSourceBitrate() {
        let r = Recording(url: URL(fileURLWithPath: "/tmp/x.mov"), title: "x", createdAt: Date(), size: 10_000_000, duration: 100,
                          width: 3456, height: 2234, videoCodec: "HEVC", frameRate: 30, audioTracks: 1, bitrate: 800_000)
        let plan = ExportPlan.make(.compatible1080, custom: CustomExport(), recording: r)
        XCTAssertLessThanOrEqual(plan.estimatedBytes, Int64(Double(800_000 + 160_000) / 8 * 100))
        XCTAssertTrue(plan.suffix.contains("1080p"))
        XCTAssertFalse(ExportPreset.audioOnly.isAvailable(for: Recording(url: r.url, title: "", createdAt: Date(), size: 1, duration: 1, width: 10, height: 10, videoCodec: nil, frameRate: nil, audioTracks: 0, bitrate: 0)))
    }
}

@MainActor
final class LibraryTests: XCTestCase {
    func testScanRenameAndHiddenFiles() async throws {
        let folder = TestMedia.tempDir("library")
        let cache = TestMedia.tempDir("library-cache")
        // A real 1 s file to scan.
        let writer = try RecordingWriter(url: folder.appendingPathComponent("Lecture One.mov"), fileType: .mov,
                                         video: .init(width: 320, height: 180, fps: 30, codec: .h264, bitrate: 500_000),
                                         audio: [], queue: DispatchQueue(label: "lib"), realTime: true)
        var began = false
        TestMedia.feed(writer: writer, start: 0, seconds: 1, width: 320, height: 180, mic: false, system: false) { _ in
            if !began { writer.begin(at: .zero); began = true }
        }
        _ = try TestMedia.finish(writer, at: 1)
        try Data("junk".utf8).write(to: folder.appendingPathComponent("\(FileNaming.inProgressPrefix)x.mov"))
        try Data("text".utf8).write(to: folder.appendingPathComponent("notes.txt"))

        let lib = RecordingLibrary(folder: folder, cacheDirectory: cache)
        await lib.refreshNow()
        XCTAssertEqual(lib.recordings.count, 1, "hidden in-progress and non-media files ignored")
        let rec = try XCTUnwrap(lib.recordings.first)
        XCTAssertEqual(rec.title, "Lecture One")
        XCTAssertEqual(rec.width, 320)
        XCTAssertEqual(rec.duration, 1, accuracy: 0.1)
        XCTAssertEqual(rec.videoCodec, "H.264")

        let newURL = try lib.rename(rec, to: "Lecture 1: Intro")
        XCTAssertEqual(newURL.lastPathComponent, "Lecture 1- Intro.mov")
        XCTAssertTrue(FileManager.default.fileExists(atPath: newURL.path))
        XCTAssertThrowsError(try lib.rename(lib.recordings[0], to: "   "))

        // Metadata comes from the cache on a second scan (fast path).
        let lib2 = RecordingLibrary(folder: folder, cacheDirectory: cache)
        await lib2.refreshNow()
        XCTAssertEqual(lib2.recordings.first?.title, "Lecture 1- Intro")
    }

    func testSortOrders() async throws {
        let lib = RecordingLibrary(folder: TestMedia.tempDir("empty"), cacheDirectory: TestMedia.tempDir("empty-cache"))
        await lib.refreshNow()
        XCTAssertTrue(lib.recordings.isEmpty)
        lib.sortOrder = .largest
        XCTAssertEqual(lib.totalSize, 0)
    }
}

/// Re-encoding splits the video into chunks that are encoded at the same time. The result has to be
/// indistinguishable from one continuous encode.
final class ParallelExportTests: XCTestCase {
    private struct Frame: Equatable { let number: Int; let time: CMTime }

    private static let width = 640, height = 360, bits = 12
    nonisolated(unsafe) private static var cached: (url: URL, times: [CMTime])?

    // MARK: Test media

    /// A frame that carries its own number as a row of black and white blocks.
    private static func numbered(_ n: Int) -> CVPixelBuffer {
        let buffer = TestMedia.pixelBuffer(width: width, height: height, luma: UInt8(n % 100))
        CVPixelBufferLockBaseAddress(buffer, [])
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!, stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let block = width / bits
        for bit in 0..<bits {
            for row in 0..<height / 2 { memset(y + row * stride + bit * block, (n >> bit) & 1 == 1 ? 220 : 30, block) }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private static func number(in buffer: CVPixelBuffer) -> Int {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer), stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        return (0..<bits).reduce(0) { $0 | (y[h / 4 * stride + (2 * $1 + 1) * w / (2 * bits)] > 125 ? 1 << $1 : 0) }
    }

    /// Room noise, with a loud tone when `beep` is set.
    private static func sound(beep: Bool, startFrame: Int) -> CMSampleBuffer {
        let buffer = TestMedia.audioBuffer(frames: 480, channels: 1, sampleRate: 48_000, frequency: 1000, amplitude: beep ? 0.6 : 0,
                                           startFrame: startFrame, pts: CMTime(value: CMTimeValue(startFrame), timescale: 48_000))
        if !beep {
            let noise = (0..<480).map { _ in Float.random(in: -0.02...0.02) }
            noise.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: CMSampleBufferGetDataBuffer(buffer)!, offsetIntoDestination: 0, dataLength: $0.count) }
        }
        return buffer
    }

    /// 40 s with uneven gaps between frames (like a screen recording), a rotation flag, and
    /// 0.1 s beeps at 5, 15, 25 and 35 s.
    private func source() async throws -> (url: URL, times: [CMTime]) {
        if let c = Self.cached { return c }
        let url = TestMedia.tempDir("parallel-src").appendingPathComponent("uneven.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Self.width, AVVideoHeightKey: Self.height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 3_000_000, AVVideoMaxKeyFrameIntervalDurationKey: 2],
        ])
        video.mediaTimeScale = 60_000
        video.transform = CGAffineTransform(rotationAngle: .pi / 2)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000,
        ])
        writer.add(video); writer.add(audio)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var times: [CMTime] = []
        var ticks: Int64 = 0, sample = 0
        let gaps: [Int64] = [2000, 2000, 1000, 3000, 2000, 5000, 1000, 2000, 7000, 2000]
        while ticks < 40 * 60_000 || sample < 40 * 48_000 {
            var idle = true
            if ticks < 40 * 60_000, video.isReadyForMoreMediaData {
                let t = CMTime(value: ticks, timescale: 60_000)
                XCTAssertTrue(adaptor.append(Self.numbered(times.count), withPresentationTime: t))
                times.append(t)
                ticks += gaps[times.count % gaps.count]
                idle = false
            }
            if sample < 40 * 48_000, audio.isReadyForMoreMediaData {
                let at = Double(sample) / 48_000
                let beep = [5.0, 15, 25, 35].contains { at >= $0 && at < $0 + 0.1 }
                XCTAssertTrue(audio.append(Self.sound(beep: beep, startFrame: sample)))
                sample += 480
                idle = false
            }
            if ticks >= 40 * 60_000 { video.markAsFinished() }
            if idle { try await Task.sleep(nanoseconds: 1_000_000) }
        }
        audio.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 40, timescale: 1))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        Self.cached = (url, times)
        return (url, times)
    }

    // MARK: Reading results back

    private func frames(_ asset: AVAsset) async throws -> [Frame] {
        let reader = try AVAssetReader(asset: asset)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        reader.add(output)
        reader.startReading()
        var out: [Frame] = []
        while let s = output.copyNextSampleBuffer() {
            if let image = CMSampleBufferGetImageBuffer(s) { out.append(Frame(number: Self.number(in: image), time: CMSampleBufferGetPresentationTimeStamp(s))) }
        }
        XCTAssertEqual(reader.status, .completed)
        return out
    }

    /// Stored order: decode times always increase and are never after the display time.
    private func assertDecodeOrder(_ url: URL, line: UInt = #line) async throws {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        reader.startReading()
        var last = CMTime.negativeInfinity
        while let s = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(s) > 0 else { continue }
            let shown = CMSampleBufferGetPresentationTimeStamp(s)
            let decoded = CMSampleBufferGetDecodeTimeStamp(s).isValid ? CMSampleBufferGetDecodeTimeStamp(s) : shown
            XCTAssertGreaterThan(decoded, last, line: line)
            XCTAssertLessThanOrEqual(decoded, shown, line: line)
            last = decoded
        }
        let formats = try await track.load(.formatDescriptions)
        XCTAssertEqual(formats.count, 1, "one format for the whole track", line: line)
    }

    private func assertSameFrames(_ a: [Frame], _ b: [Frame], line: UInt = #line) {
        XCTAssertEqual(a.map(\.number), b.map(\.number), "same pictures in the same order", line: line)
        XCTAssertEqual(a.count, b.count, line: line)
        let worst = zip(a, b).map { abs(($0.time - $1.time).seconds) }.max() ?? 1
        XCTAssertLessThan(worst, 0.001, "same times", line: line)
    }

    /// Times (s) at which a beep starts.
    private func beeps(_ url: URL) async throws -> [Double] {
        let env = try await AudioEnvelope.analyze(AVURLAsset(url: url), windowSeconds: 0.005)
        return env.levels.indices.dropFirst().filter { env.levels[$0] > -20 && env.levels[($0 - min($0, 20))..<$0].allSatisfy { $0 < -20 } }.map { Double($0) * 0.005 }
    }

    private func leftovers(_ url: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []).filter { $0.contains(".partial") || $0.contains(".sb-") }
    }

    private func options(_ codec: VideoCodecOption = .h264, maxHeight: Int? = 180, audio: Int = 160_000) -> MediaTranscoder.Options {
        .init(fileType: codec == .h264 ? .mp4 : .mov, video: .reencode(maxHeight: maxHeight, codec: codec, quality: .standard), audio: .mix(bitrate: audio))
    }

    // MARK: Tests

    func testEveryFrameArrivesOnceAndOnTime() async throws {
        let (src, times) = try await source()
        let expected = times.enumerated().map { Frame(number: $0.offset, time: $0.element) }
        assertSameFrames(try await frames(AVURLAsset(url: src)), expected)
        for (codec, height) in [(VideoCodecOption.h264, 180), (.hevc, 180), (.h264, 360)] {
            let dest = TestMedia.tempDir("parallel-\(codec)-\(height)").appendingPathComponent(codec == .h264 ? "out.mp4" : "out.mov")
            let t = MediaTranscoder()
            let lock = NSLock()
            var progress: [Double] = []
            try await t.run(source: src, destination: dest, options: options(codec, maxHeight: height)) { p in lock.withLock { progress.append(p) } }
            XCTAssertTrue(t.usedParallel)
            assertSameFrames(try await frames(AVURLAsset(url: dest)), expected)
            try await assertDecodeOrder(dest)
            XCTAssertEqual(leftovers(dest), [])

            let asset = AVURLAsset(url: dest)
            let length = try await asset.load(.duration).seconds
            XCTAssertEqual(length, 40, accuracy: 0.02)
            let track = try await asset.loadTracks(withMediaType: .video)[0]
            let (size, transform, formats) = try await track.load(.naturalSize, .preferredTransform, .formatDescriptions)
            XCTAssertEqual(Int(size.height), height)
            XCTAssertEqual(transform.b, 1, accuracy: 0.001, "rotation kept")
            XCTAssertEqual(CMFormatDescriptionGetExtension(formats[0], extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String,
                           kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 as String, "colours tagged")

            XCTAssertEqual(progress, progress.sorted(), "progress never goes back")
            XCTAssertEqual(progress.last, 1)
            XCTAssertGreaterThan(progress.count, 50, "progress moves in small steps")
        }
    }

    func testEditedAndSpedUpVideoMatchesSingleStream() async throws {
        let (src, _) = try await source()
        var plan = EditPlan(sourceDuration: 40)
        plan.cut([.init(start: 3.013, end: 7.7), .init(start: 19.99, end: 21.4)])
        plan.speed = 1.5
        let comp = try await EditRenderer.composition(source: AVURLAsset(url: src), plan: plan)
        let dir = TestMedia.tempDir("parallel-edit")
        let fast = MediaTranscoder(), single = MediaTranscoder()
        single.allowsParallel = false
        let a = dir.appendingPathComponent("fast.mov"), b = dir.appendingPathComponent("single.mov")
        try await fast.run(asset: comp, destination: a, options: options(.hevc))
        try await single.run(asset: comp, destination: b, options: options(.hevc))
        XCTAssertTrue(fast.usedParallel)
        XCTAssertFalse(single.usedParallel)
        let got = try await frames(AVURLAsset(url: a)), wanted = try await frames(comp)
        XCTAssertEqual(got.map(\.number), wanted.map(\.number), "same pictures in the same order")
        XCTAssertLessThan(zip(got, wanted).map { abs(($0.time - $1.time).seconds) }.max() ?? 1, 0.001)
        let old = try await frames(AVURLAsset(url: b))
        XCTAssertEqual(got.count, old.count)
        try await assertDecodeOrder(a)
        let (x, y) = (try await beeps(a), try await beeps(b))
        XCTAssertEqual(x.count, y.count)
        for (i, j) in zip(x, y) { XCTAssertEqual(i, j, accuracy: 0.011, "sound stays with the picture") }
        XCTAssertGreaterThan(x.count, 1)
    }

    func testAudioIsCopiedOnlyWhenThatIsHarmless() async throws {
        let (src, _) = try await source()
        let asset = AVURLAsset(url: src)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let same = await MediaTranscoder.canCopyAudio(asset: asset, tracks: audio, targetBitrate: 160_000)
        XCTAssertTrue(same)
        let smaller = await MediaTranscoder.canCopyAudio(asset: asset, tracks: audio, targetBitrate: 64_000)
        XCTAssertFalse(smaller, "the source is above the target")
        let several = await MediaTranscoder.canCopyAudio(asset: asset, tracks: audio + audio, targetBitrate: 160_000)
        XCTAssertFalse(several, "several tracks have to be mixed")
        let comp = try await EditRenderer.composition(source: asset, plan: EditPlan(sourceDuration: 40))
        let edited = await MediaTranscoder.canCopyAudio(asset: comp, tracks: try await comp.loadTracks(withMediaType: .audio), targetBitrate: 160_000)
        XCTAssertFalse(edited, "edits go through the mixer")

        let want = try await beeps(src)
        XCTAssertEqual(want.count, 4)
        for target in [160_000, 64_000] { // copied, then re-encoded
            let dest = TestMedia.tempDir("parallel-audio-\(target)").appendingPathComponent("a.mp4")
            let t = MediaTranscoder()
            try await t.run(source: src, destination: dest, options: options(audio: target))
            XCTAssertTrue(t.usedParallel)
            let got = try await beeps(dest)
            XCTAssertEqual(got.count, 4)
            for (g, w) in zip(got, want) { XCTAssertEqual(g, w, accuracy: 0.006, "in sync at target \(target)") }
        }
    }

    func testFailingChunkFallsBackToSingleStream() async throws {
        let (src, times) = try await source()
        let dest = TestMedia.tempDir("parallel-fallback").appendingPathComponent("out.mp4")
        let t = MediaTranscoder()
        t.chunkHook = { if $0 == 2 { throw CocoaError(.featureUnsupported) } }
        try await t.run(source: src, destination: dest, options: options())
        XCTAssertFalse(t.usedParallel)
        assertSameFrames(try await frames(AVURLAsset(url: dest)), times.enumerated().map { Frame(number: $0.offset, time: $0.element) })
        XCTAssertEqual(leftovers(dest), [])
    }

    func testCancelStopsQuicklyAndLeavesNothing() async throws {
        let (src, _) = try await source()
        for single in [false, true] {
            let dest = TestMedia.tempDir("parallel-cancel-\(single)").appendingPathComponent("out.mp4")
            let t = MediaTranscoder()
            t.allowsParallel = !single
            let asked = OSAllocatedUnfairLock(initialState: Date?.none)
            do {
                try await t.run(source: src, destination: dest, options: options()) { p in
                    if p > 0.3, asked.withLock({ d in defer { d = d ?? Date() }; return d == nil }) { t.cancel() }
                }
                XCTFail("should throw")
            } catch MediaTranscoder.TranscodeError.cancelled {
            } catch { XCTFail("\(error)") }
            XCTAssertLessThan(Date().timeIntervalSince(asked.withLock { $0 } ?? .distantPast), 2)
            let files = try FileManager.default.contentsOfDirectory(atPath: dest.deletingLastPathComponent().path)
            XCTAssertEqual(files, [], "single stream: \(single)")
        }
    }

    func testShortVideoUsesSingleStream() async throws {
        let (src, _) = try await source()
        var plan = EditPlan(sourceDuration: 40)
        plan.trim(start: 0, end: 5)
        let comp = try await EditRenderer.composition(source: AVURLAsset(url: src), plan: plan)
        let t = MediaTranscoder()
        try await t.run(asset: comp, destination: TestMedia.tempDir("parallel-short").appendingPathComponent("s.mp4"), options: options())
        XCTAssertFalse(t.usedParallel)
    }

    /// The command-line tool exits as soon as it is done, which used to strand AVFoundation's scratch file.
    func testCommandLineExportLeavesNoHiddenFiles() async throws {
        let (src, _) = try await source()
        let dir = TestMedia.tempDir("parallel-cli")
        func command(_ output: URL) throws -> Process {
            let p = Process()
            p.executableURL = Bundle.main.executableURL
            p.arguments = ["--cli", "export", src.path, "--preset", "compatible1080", "--output", output.path]
            p.standardOutput = Pipe()
            p.standardError = FileHandle.nullDevice
            try p.run()
            return p
        }
        let done = dir.appendingPathComponent("done.mp4")
        let ok = try command(done)
        let text = (ok.standardOutput as! Pipe).fileHandleForReading.readDataToEndOfFile()
        ok.waitUntilExit()
        XCTAssertEqual(ok.terminationStatus, 0)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: text) as? [String: Any])
        XCTAssertEqual(json["ok"] as? Bool, true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["done.mp4"])

        // Ctrl-C once the output has been started.
        let stopped = try command(dir.appendingPathComponent("stopped.mp4"))
        let deadline = Date().addingTimeInterval(20)
        while leftovers(done).isEmpty, stopped.isRunning, Date() < deadline { usleep(2_000) }
        XCTAssertTrue(stopped.isRunning, "interrupted while exporting")
        stopped.interrupt()
        stopped.waitUntilExit()
        XCTAssertEqual(stopped.terminationStatus, 130)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["done.mp4"])
    }

    func testDecodeClock() throws {
        func t(_ v: [Int64]) -> [CMTime] { v.map { CMTime(value: $0, timescale: 600) } }
        // Shown 0 20 40 60 80 stored as I P B b b, then a chunk that reorders more deeply and has uneven gaps.
        let chunks: [[Int64]] = [[0, 80, 40, 20, 60], [100, 260, 180, 120, 110, 130, 200, 190, 210], [300], [320, 340, 900]]
        for order in [chunks, [chunks[2], chunks[3]].map { $0 }] {
            var clock = DecodeClock(timeScale: 600)
            var last = CMTime.negativeInfinity
            for chunk in order {
                let decode = try clock.times(t(chunk))
                XCTAssertEqual(decode.count, chunk.count)
                for (d, shown) in zip(decode, t(chunk)) {
                    XCTAssertGreaterThan(d, last)
                    XCTAssertLessThanOrEqual(d, shown)
                    last = d
                }
            }
        }
        var clock = DecodeClock(timeScale: 600)
        _ = try clock.times(t([0, 20]))
        XCTAssertThrowsError(try clock.times(t([20, 40])), "a frame repeated across a join is caught")
    }
}
