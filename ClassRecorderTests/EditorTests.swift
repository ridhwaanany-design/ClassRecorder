@preconcurrency import AVFoundation
import XCTest
@testable import ClassRecorder

final class EditPlanTests: XCTestCase {
    func testTrimCutAndRemoved() {
        var p = EditPlan(sourceDuration: 100)
        XCTAssertTrue(p.isIdentity)
        p.trim(start: 10, end: 90)
        XCTAssertEqual(p.keptDuration, 80, accuracy: 1e-9)
        p.cut(start: 40, end: 50)
        XCTAssertEqual(p.keep, [.init(start: 10, end: 40), .init(start: 50, end: 90)])
        XCTAssertEqual(p.removed, [.init(start: 0, end: 10), .init(start: 40, end: 50), .init(start: 90, end: 100)])
        XCTAssertFalse(p.isKept(45))
        XCTAssertEqual(p.nextKept(from: 45), 50)
        XCTAssertNil(p.nextKept(from: 95))
        XCTAssertEqual(p.outputTime(forSource: 60), 40, accuracy: 1e-9) // 30 kept before 40 + 10 after 50
        p.speed = 2
        XCTAssertEqual(p.outputDuration, 35, accuracy: 1e-9)
        XCTAssertEqual(p.outputTime(forSource: 60), 20, accuracy: 1e-9)
    }

    func testCutsMergeAndIgnoreSlivers() {
        var p = EditPlan(sourceDuration: 10)
        p.cut([.init(start: 2, end: 3), .init(start: 2.5, end: 4), .init(start: 4.01, end: 5)])
        // 4.0–4.01 is a 10 ms sliver: dropped rather than kept as a flash frame.
        XCTAssertEqual(p.keep, [.init(start: 0, end: 2), .init(start: 5, end: 10)])
        p.cut(start: -5, end: 1)
        XCTAssertEqual(p.keep.first?.start, 1)
        p.trim(start: 20, end: 30)
        XCTAssertTrue(p.keep.isEmpty)
    }

    func testCodableRoundTrip() throws {
        var p = EditPlan(sourceDuration: 60)
        p.cut(start: 5, end: 10); p.speed = 1.5
        let back = try JSONDecoder().decode(EditPlan.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back, p)
    }

    func testSilenceDetectionWithPadding() {
        // 20 ms windows: 2 s speech, 2 s silence, 2 s speech, 0.4 s silence (too short), 1 s speech, 1.5 s silence at the end.
        var levels: [Float] = []
        func add(_ seconds: Double, _ db: Float) { levels += Array(repeating: db, count: Int(seconds / 0.02)) }
        add(2, -18); add(2, -70); add(2, -20); add(0.4, -72); add(1, -19); add(1.5, -75)
        let env = AudioEnvelope(levels: levels, windowSeconds: 0.02)
        XCTAssertLessThan(env.suggestedThreshold, -25)
        XCTAssertGreaterThan(env.suggestedThreshold, -70)
        let s = env.silences(threshold: -45, minimumSilence: 0.8, padding: 0.15)
        XCTAssertEqual(s.count, 2)
        XCTAssertEqual(s[0].start, 2.15, accuracy: 0.03)
        XCTAssertEqual(s[0].end, 3.85, accuracy: 0.03)
        XCTAssertEqual(s[1].end, env.duration, accuracy: 0.03, "no padding needed at the very end")
        XCTAssertEqual(env.waveform(buckets: 10).count, 10, accuracy: 1)
    }
}

final class EditRenderTests: XCTestCase {
    /// 12 s source: tone 0–3, silence 3–6, tone 6–9, silence 9–12.
    private func makeSource() throws -> URL {
        let dir = TestMedia.tempDir("edit-src")
        let writer = try RecordingWriter(
            url: dir.appendingPathComponent("lecture.mov"), fileType: .mov,
            video: .init(width: 1280, height: 720, fps: 30, codec: .hevc, bitrate: 3_000_000),
            audio: [.init(kind: .microphone, channels: 1, bitrate: 96_000)],
            queue: DispatchQueue(label: "edit-src"), realTime: true)
        var began = false
        TestMedia.feed(writer: writer, start: 0, seconds: 12, width: 1280, height: 720, system: false,
                       micAmplitude: { t in (t < 3 || (t >= 6 && t < 9)) ? 0.5 : 0 }) { _ in
            if !began { writer.begin(at: .zero); began = true }
        }
        return try TestMedia.finish(writer, at: 12)
    }

    func testAnalyzeRemoveSilenceAndRenderPassthrough() async throws {
        let src = try makeSource()
        let asset = AVURLAsset(url: src)
        let started = Date()
        let env = try await AudioEnvelope.analyze(asset)
        let analysis = Date().timeIntervalSince(started)
        XCTAssertEqual(env.duration, 12, accuracy: 0.2)
        let silences = env.silences(threshold: env.suggestedThreshold, minimumSilence: 0.8)
        XCTAssertEqual(silences.count, 2, "\(silences)")
        var plan = EditPlan(sourceDuration: try await asset.load(.duration).seconds)
        plan.cut(silences)
        XCTAssertEqual(plan.keptDuration, 6.3, accuracy: 0.25, "two 3 s tones plus 0.15 s padding")

        let dest = TestMedia.tempDir("edit-out").appendingPathComponent("cut.mov")
        let t0 = Date()
        try await EditRenderer.render(source: src, plan: plan, destination: dest)
        let renderTime = Date().timeIntervalSince(t0)
        let probe = await MediaProbe.inspect(dest)
        XCTAssertEqual(probe.duration, plan.outputDuration, accuracy: 0.15)
        XCTAssertEqual(probe.codec, "HEVC", "passthrough keeps the original encoding")
        XCTAssertLessThan(renderTime, 2.0, "cuts must be near-instant (took \(renderTime)s)")
        XCTAssertLessThan(analysis, 2.0)
        // The output should be (almost) all tone now.
        let outEnv = try await AudioEnvelope.analyze(AVURLAsset(url: dest))
        let quiet = outEnv.levels.filter { $0 < -45 }.count
        XCTAssertLessThan(Double(quiet) / Double(max(outEnv.levels.count, 1)), 0.12)
    }

    func testSpeedUpHalvesDurationAndKeepsAudio() async throws {
        let src = try makeSource()
        var plan = EditPlan(sourceDuration: 12)
        plan.trim(start: 0, end: 9)
        plan.speed = 1.5
        let dest = TestMedia.tempDir("edit-speed").appendingPathComponent("fast.mov")
        try await EditRenderer.render(source: src, plan: plan, destination: dest)
        let p = await MediaProbe.inspect(dest)
        XCTAssertEqual(p.duration, 6, accuracy: 0.2)
        XCTAssertEqual(p.videoTracks, 1)
        XCTAssertEqual(p.audioTracks, 1)
        XCTAssertEqual(p.height, 720)
        let peaks = try await TestMedia.channelPeaks(dest, from: 0.2, to: 1.8)
        XCTAssertGreaterThan(peaks.max() ?? -160, -12, "tone still audible after speed-up")
    }

    func testAudioOnlyM4AEdit() async throws {
        let src = try makeSource()
        let m4a = TestMedia.tempDir("edit-m4a").appendingPathComponent("a.m4a")
        try await MediaTranscoder().run(source: src, destination: m4a, options: .init(fileType: .m4a, video: .none, audio: .passthrough))
        var plan = EditPlan(sourceDuration: 12)
        plan.cut(start: 3, end: 6)
        let out = m4a.deletingLastPathComponent().appendingPathComponent("a-edit.m4a")
        try await EditRenderer.render(source: m4a, plan: plan, destination: out)
        let p = await MediaProbe.inspect(out)
        XCTAssertEqual(p.duration, 9, accuracy: 0.2)
        XCTAssertEqual(p.videoTracks, 0)
    }
}
