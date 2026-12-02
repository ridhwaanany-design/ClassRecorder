import XCTest
import AVFoundation
@testable import ClassRecorder

/// One test per finding of the independent audit (2 Dec 2026), so none can come back.
final class AuditRegressionTests: XCTestCase {
    var dir: URL!
    override func setUp() { dir = TestMedia.tempDir("audit") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    /// A 3-second AAC tone, written directly (no recording).
    func tone(_ name: String = "tone.m4a") throws -> URL {
        let url = dir.appendingPathComponent(name)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1])
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 44_100 * 3)!
        buf.frameLength = 44_100 * 3
        for i in 0..<Int(buf.frameLength) { buf.floatChannelData![0][i] = 0.3 * sin(Float(i) * 2 * .pi * 440 / 44_100) }
        try file.write(from: buf)
        return url
    }

    func sentinel(_ url: URL) -> Data { (try? Data(contentsOf: url)) ?? Data() }

    // 1. Outputs never destroy the source, a folder, or an existing file.
    func testEditAndExportNeverDestroyInputsOrFolders() async throws {
        let src = try tone()
        let before = sentinel(src)
        var plan = EditPlan(sourceDuration: 3)
        plan.trim(start: 0, end: 2)

        do { try await EditRenderer.render(source: src, plan: plan, destination: src); XCTFail("rendering onto the source must fail") }
        catch { XCTAssertTrue(error is SafeOutput.Problem, "\(error)") }
        XCTAssertEqual(sentinel(src), before, "source untouched")

        let link = dir.appendingPathComponent("link.m4a")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: src)
        do { try await EditRenderer.render(source: src, plan: plan, destination: link); XCTFail("a symlink to the source is the source") } catch {}
        XCTAssertEqual(sentinel(src), before)

        let folder = dir.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("keep me".utf8).write(to: folder.appendingPathComponent("valuable.txt"))
        do { try await EditRenderer.render(source: src, plan: plan, destination: folder); XCTFail("a folder is not an output") } catch {}
        do { try await MediaTranscoder().run(source: src, destination: folder, options: ExportPlan.make(.audioOnly, custom: .init(), recording: Recording(url: src, title: "t", createdAt: Date(), size: 1, duration: 3, width: nil, height: nil, videoCodec: nil, frameRate: nil, audioTracks: 1, bitrate: 64_000)).options); XCTFail() } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("valuable.txt").path), "folder contents survive")

        // CLI: an existing --output is refused before anything happens.
        let other = dir.appendingPathComponent("other.m4a")
        try Data("unrelated".utf8).write(to: other)
        for cmd in ["edit", "export"] {
            let r = await Automation.runFileCommand(cmd, ["path": src.path, "trim": "0-2", "preset": "audioOnly", "output": other.path])
            XCTAssertEqual(r["ok"] as? Bool, false, "\(cmd): \(r)")
            XCTAssertEqual(sentinel(other), Data("unrelated".utf8), "\(cmd) left the existing file alone")
            let r2 = await Automation.runFileCommand(cmd, ["path": src.path, "trim": "0-2", "preset": "audioOnly", "output": src.path])
            XCTAssertEqual(r2["ok"] as? Bool, false)
            XCTAssertEqual(sentinel(src), before, "\(cmd) left the source alone")
        }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(".partial-") }
        XCTAssertEqual(leftovers, [], "no temporary files left behind")
    }

    // 2. Same name, different extension: separate transcripts and notes.
    func testSidecarsDontCollideAcrossExtensions() throws {
        let a = dir.appendingPathComponent("same.mov"), b = dir.appendingPathComponent("same.mp4")
        try TranscriptFile.save(Transcript(title: "A", language: "en", createdAt: Date(), segments: [.init(start: 0, end: 1, text: "first recording")]), for: a)
        try TranscriptFile.save(Transcript(title: "B", language: "en", createdAt: Date(), segments: [.init(start: 0, end: 1, text: "second recording")]), for: b)
        XCTAssertEqual(TranscriptFile.load(for: a)?.segments.first?.text, "first recording")
        XCTAssertEqual(TranscriptFile.load(for: b)?.segments.first?.text, "second recording")
        XCTAssertNotEqual(NotesFile.jsonURL(for: a), NotesFile.jsonURL(for: b))
        XCTAssertNotEqual(NotesFile.markdownURL(for: a), NotesFile.markdownURL(for: b))
    }

    // 3. The edit guard rejects changed meaning, numbers and markers.
    func testEditGuardKeepsFacts() {
        XCTAssertFalse(NotesAssembly.acceptEdit(original: "The treatment does not prevent infection in children.",
                                                edited: "The treatment does prevent infection in children."), "negation removed")
        XCTAssertFalse(NotesAssembly.acceptEdit(original: "Take 5 milligrams twice a day with water.",
                                                edited: "Take 50 milligrams twice a day with water."), "number changed")
        XCTAssertFalse(NotesAssembly.acceptEdit(original: "He said «A1» and then explained it.",
                                                edited: "He said «A1» «A1» and then explained it."), "marker duplicated")
        XCTAssertFalse(NotesAssembly.acceptEdit(original: "First «A1» then «A2» were recited.", edited: "First «A2» then «A1» were recited."), "markers reordered")
        XCTAssertTrue(NotesAssembly.acceptEdit(original: "there are four daily prayers um that we pray", edited: "There are 4 daily prayers that we pray."),
                      "a number written as digits is the same number")
        XCTAssertTrue(NotesAssembly.acceptEdit(original: "you dont need to say it out loud", edited: "You don't need to say it out loud."))
    }

    // 4. Audio-only edits into .mov / .mp4 work (or fail cleanly) instead of aborting.
    func testAudioOnlyEditToMovieContainers() async throws {
        let src = try tone()
        var plan = EditPlan(sourceDuration: 3)
        plan.trim(start: 0, end: 2)
        for ext in ["mov", "mp4", "m4a"] {
            let out = dir.appendingPathComponent("cut.\(ext)")
            do {
                try await EditRenderer.render(source: src, plan: plan, destination: out)
                let d = try await AVURLAsset(url: out).load(.duration).seconds
                XCTAssertEqual(d, 2, accuracy: 0.15, ext)
            } catch {
                XCTAssertFalse(FileManager.default.fileExists(atPath: out.path), "\(ext): clean failure leaves nothing (\(error))")
            }
        }
    }

    // 5. Malformed timestamps are text, and nothing renders a crash.
    func testMalformedTimestampsAreSafe() {
        let t = TranscriptFile.parse("[00:nan] Hello.\n[00:inf] Hi.\n[00:1e30] Hey.\n[99999:00:00] Far.\n[00:05] Fine.", fallbackTitle: "x")
        XCTAssertTrue(t.segments.allSatisfy { $0.start.isFinite && $0.start < 1_000_000 })
        for f in TranscriptFile.Format.allCases { _ = TranscriptFile.render(t, as: f) }
        XCTAssertEqual(TranscriptFile.stamp(.nan), "00:00:00")
        XCTAssertEqual(TranscriptFile.stamp(.infinity), "00:00:00")
        XCTAssertEqual(NotesRenderer.clock(-.infinity), "0:00")
    }

    // 6. A negative limit is clamped, not fatal.
    func testNegativeLimit() async throws {
        _ = try tone()
        let r = await Automation.runFileCommand("list", ["folder": dir.path, "limit": -1])
        XCTAssertEqual(r["ok"] as? Bool, true)
        XCTAssertEqual((r["recordings"] as? [Any])?.count, 0)
        let s = await Automation.runFileCommand("search", ["folder": dir.path, "query": "x", "limit": -5])
        XCTAssertEqual(s["ok"] as? Bool, true)
    }

    // 7. Saving keeps exact timings; editing the text by hand falls back to parsing it.
    func testTranscriptTimingSurvivesSaving() throws {
        let media = dir.appendingPathComponent("timing.m4a")
        let t = Transcript(title: "T", language: "en", createdAt: Date(), segments: [
            .init(start: 0.2, end: 0.4, text: "one"), .init(start: 0.7, end: 0.9, text: "two"), .init(start: 10, end: 30, text: "a long slow line"),
        ])
        try TranscriptFile.save(t, for: media)
        let back = try XCTUnwrap(TranscriptFile.load(for: media))
        XCTAssertEqual(back.segments.map(\.start), [0.2, 0.7, 10])
        XCTAssertEqual(back.segments.map(\.end), [0.4, 0.9, 30])
        let srt = TranscriptFile.render(back, as: .srt)
        XCTAssertTrue(srt.contains("00:00:00,200 --> 00:00:00,400"), srt)
        // Hand edit: the text wins.
        let txt = TranscriptFile.url(for: media)
        try (try String(contentsOf: txt, encoding: .utf8)).replacingOccurrences(of: "two", with: "TWO").write(to: txt, atomically: true, encoding: .utf8)
        XCTAssertEqual(TranscriptFile.load(for: media)?.segments[1].text, "TWO")
    }

    // 8. Two folders' files with the same name never share cached facts.
    func testCacheIsPerPath() async throws {
        let a = dir.appendingPathComponent("A", isDirectory: true), b = dir.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        let t = try tone("class.m4a")
        try FileManager.default.copyItem(at: t, to: a.appendingPathComponent("class.m4a"))
        try FileManager.default.copyItem(at: t, to: b.appendingPathComponent("class.m4a"))
        let (_, cacheA) = await RecordingLibrary.scan(folder: a, cache: [:])
        XCTAssertTrue(cacheA.keys.allSatisfy { $0.contains("/A/") }, "\(cacheA.keys)")
    }

    // 9. A newline in a title can't inject transcript lines.
    func testNewlineInTitle() {
        let t = Transcript(title: "Class\n[00:00:02] Injected from filename", language: "en", createdAt: Date(),
                           segments: [.init(start: 5, end: 6, text: "Real line.")])
        let back = TranscriptFile.parse(TranscriptFile.serialize(t), fallbackTitle: "x")
        XCTAssertEqual(back.segments.map(\.text), ["Real line."])
    }

    // 10. A symlinked recording is a recording.
    func testSymlinkedRecording() async throws {
        let src = try tone()
        let link = dir.appendingPathComponent("tone-link.m4a")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: src)
        let info = await Automation.runFileCommand("info", ["path": link.path])
        XCTAssertEqual(info["ok"] as? Bool, true, "\(info)")
        let (items, _) = await RecordingLibrary.scan(folder: dir, cache: [:])
        XCTAssertTrue(items.contains { $0.url.lastPathComponent == "tone-link.m4a" })
    }

    // 11. The CLI refuses missing or malformed values and extra paths.
    func testStrictCLIParsing() {
        XCTAssertNotNil(CLI.parse("transcribe", ["file.m4a", "--language"]).1)
        XCTAssertNotNil(CLI.parse("edit", ["file.m4a", "--speed", "abc"]).1)
        XCTAssertNotNil(CLI.parse("transcribe", ["file.m4a", "--language", "--also", "ar-SA"]).1)
        XCTAssertNotNil(CLI.parse("info", ["a.m4a", "b.m4a"]).1)
        let ok = CLI.parse("edit", ["file.m4a", "--speed", "1.5", "--silence-threshold", "-40", "--cut", "1:00-2:00"])
        XCTAssertNil(ok.1)
        XCTAssertEqual(ok.0["silence_threshold_db"] as? Double, -40, "negative numbers are values")
    }

    // 12. MCP: parse errors, invalid envelopes and unknown protocol versions.
    @MainActor func testMCPProtocolEdges() async {
        let server = MCPServer()
        let invalid = await server.handle(["id": 1, "method": "ping"])
        XCTAssertEqual((invalid?["error"] as? Automation.JSON)?["code"] as? Int, -32600)
        let future = await server.handle(["jsonrpc": "2.0", "id": 2, "method": "initialize", "params": ["protocolVersion": "2099-01-01"]])
        XCTAssertEqual((future?["result"] as? Automation.JSON)?["protocolVersion"] as? String, "2025-06-18")
        let list = await server.handle(["jsonrpc": "2.0", "id": 3, "method": "tools/list"])
        let tools = ((list?["result"] as? Automation.JSON)?["tools"] as? [Automation.JSON]) ?? []
        XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }).count, tools.count, "unique tool names")
    }
}
