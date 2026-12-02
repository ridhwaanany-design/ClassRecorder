import AppKit
@preconcurrency import AVFoundation
import ScreenCaptureKit

/// End-to-end test that runs inside the real app (so it uses the app's own permissions),
/// drives the same RecorderController the buttons use, then inspects every file produced.
///
///     ClassRecorder.app/Contents/MacOS/ClassRecorder -selftest /path/out -recordingsFolder /path/rec \
///         -defaultsSuite selftest [-scenarios screen,camera,…]
@MainActor
final class SelfTest {
    struct Check: Codable { let name: String; let passed: Bool; let detail: String }
    struct ScenarioResult: Codable {
        let name: String
        var checks: [Check] = []
        var file: String?
        var seconds: Double = 0
        var warning: String?
        var error: String?
        var passed: Bool { !checks.isEmpty && checks.allSatisfy(\.passed) }
    }
    struct Report: Codable {
        var startedAt = Date()
        var machine = ProcessInfo.processInfo.hostName
        var os = ProcessInfo.processInfo.operatingSystemVersionString
        var permissions: [String: String] = [:]
        var scenarios: [ScenarioResult] = []
        var passed: Bool { scenarios.allSatisfy(\.passed) }
    }

    let app: AppModel
    let output: URL
    weak var statusController: StatusItemController?
    private var report = Report()
    private var tone: URL?

    init(app: AppModel, output: URL, statusController: StatusItemController?) {
        self.app = app
        self.output = output
        self.statusController = statusController
    }

    func run() async {
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        log("Self-test starting. Recordings → \(app.settings.recordingsFolder.path)")
        app.settings.showFloatingControls = true
        app.settings.hideWindowWhileRecording = false
        app.settings.notifyWhenSaved = false
        app.permissions.refresh()
        await app.permissions.probeScreenAccess()
        report.permissions = [
            "screen": "\(app.permissions.screen)",
            "microphone": "\(app.permissions.microphone)",
            "camera": "\(app.permissions.camera)",
        ]
        log("Permissions: \(report.permissions)")
        tone = makeTone()
        await app.devices.refreshScreens()

        let wanted = Set(LaunchArgs.current.selfTestScenarios)
        for scenario in scenarios() where wanted.isEmpty || wanted.contains(scenario.name) {
            log("▶︎ \(scenario.name)")
            let started = Date()
            var result = await run(scenario)
            result.seconds = Date().timeIntervalSince(started)
            result.warning = app.recorder.warning
            result.error = app.recorder.lastError
            log("  \(result.passed ? "PASS" : "FAIL") \(scenario.name) (\(String(format: "%.1f", result.seconds))s)")
            for c in result.checks where !c.passed { log("    ✗ \(c.name): \(c.detail)") }
            report.scenarios.append(result)
            writeReport()
            try? await Task.sleep(nanoseconds: 600_000_000)
        }
        if wanted.isEmpty || wanted.contains("export") { report.scenarios.append(await exportScenario()) }
        if wanted.isEmpty || wanted.contains("ui") { report.scenarios.append(await uiScenario()) }
        writeReport()
        log(report.passed ? "ALL PASSED" : "SOME CHECKS FAILED")
        NSApp.terminate(nil)
    }

    // MARK: Scenarios

    struct Scenario {
        var name: String
        var options: RecordingOptions
        var seconds: Double = 5
        var pauseAfter: Double? = nil
        var pauseFor: Double = 2
        var muteMicAfter: Double? = nil
        var playTone = false
        var cancelDuringCountdown = false
        var expectExtension: String
        var expectHeight: Int? = nil
        var expectAudioTracks: Int
        var expectCodec: String? = nil
        var expectSystemAudio = false
        var expectBubbleVisible = false
        var stability = false
    }

    private func scenarios() -> [Scenario] {
        var base = RecordingOptions()
        base.countdownSeconds = 0
        base.title = "SelfTest"
        base.micDeviceID = nil
        base.displayID = CGMainDisplayID()

        var list: [Scenario] = []

        var a = base
        a.mode = .screen; a.micEnabled = true; a.systemAudioEnabled = true; a.mixAudioTracks = true
        a.codec = .hevc; a.resolution = .native; a.frameRate = 30; a.title = "SelfTest Screen Mixed"
        let mainH = app.devices.displays.first(where: { $0.id == CGMainDisplayID() })?.pixelHeight
        list.append(Scenario(name: "screen", options: a, seconds: 7, pauseAfter: 2.5, pauseFor: 2, playTone: true,
                             expectExtension: "mov", expectHeight: mainH, expectAudioTracks: 1, expectCodec: "HEVC", expectSystemAudio: true))

        var b = base
        b.mode = .screen; b.micEnabled = false; b.systemAudioEnabled = true; b.codec = .h264
        b.resolution = .p720; b.container = .mp4; b.frameRate = 60; b.title = "SelfTest 720p MP4"
        list.append(Scenario(name: "screen720mp4", options: b, seconds: 4, playTone: true,
                             expectExtension: "mp4", expectHeight: 720, expectAudioTracks: 1, expectCodec: "H.264", expectSystemAudio: true))

        var c = base
        c.mode = .screen; c.micEnabled = true; c.systemAudioEnabled = true; c.mixAudioTracks = false
        c.resolution = .p1080; c.title = "SelfTest Separate Tracks Mute"
        list.append(Scenario(name: "separateTracksMute", options: c, seconds: 6, muteMicAfter: 3, playTone: true,
                             expectExtension: "mov", expectHeight: 1080, expectAudioTracks: 2, expectSystemAudio: true))

        var d = base
        d.mode = .screenAndCamera; d.micEnabled = true; d.systemAudioEnabled = false; d.resolution = .p1080
        d.title = "SelfTest Screen Camera"
        list.append(Scenario(name: "screenCamera", options: d, seconds: 5,
                             expectExtension: "mov", expectHeight: 1080, expectAudioTracks: 1, expectBubbleVisible: true))

        var e = base
        e.mode = .camera; e.micEnabled = true; e.systemAudioEnabled = false; e.title = "SelfTest Camera"
        list.append(Scenario(name: "camera", options: e, seconds: 5, pauseAfter: 2, pauseFor: 1.5,
                             expectExtension: "mov", expectAudioTracks: 1))

        var f = base
        f.mode = .audioOnly; f.micEnabled = true; f.systemAudioEnabled = true; f.title = "SelfTest Audio"
        list.append(Scenario(name: "audioOnly", options: f, seconds: 5, playTone: true,
                             expectExtension: "m4a", expectAudioTracks: 1, expectSystemAudio: true))

        if let w = app.devices.windows.first(where: { $0.pixelWidth > 400 }) {
            var g = base
            g.mode = .screen; g.screenSource = .window; g.windowID = w.id; g.micEnabled = false; g.systemAudioEnabled = false
            g.title = "SelfTest Window"
            list.append(Scenario(name: "window", options: g, seconds: 3, expectExtension: "mov", expectAudioTracks: 0))
        }

        var h = base
        h.mode = .screen; h.countdownSeconds = 3; h.title = "SelfTest Cancelled"
        list.append(Scenario(name: "countdownCancel", options: h, seconds: 0, cancelDuringCountdown: true,
                             expectExtension: "mov", expectAudioTracks: 0))

        var s = base
        s.mode = .screen; s.micEnabled = true; s.systemAudioEnabled = true; s.resolution = .native; s.frameRate = 60
        s.title = "SelfTest Stability"
        let seconds = UserDefaults.standard.double(forKey: "stabilitySeconds")
        list.append(Scenario(name: "stability", options: s, seconds: seconds > 0 ? seconds : 60, playTone: true,
                             expectExtension: "mov", expectHeight: mainH, expectAudioTracks: 1, expectSystemAudio: true, stability: true))
        return list
    }

    private func run(_ s: Scenario) async -> ScenarioResult {
        var r = ScenarioResult(name: s.name)
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { r.checks.append(Check(name: name, passed: ok, detail: detail)) }
        let recorder = app.recorder

        if s.cancelDuringCountdown {
            let before = Set((try? FileManager.default.contentsOfDirectory(atPath: app.settings.recordingsFolder.path)) ?? [])
            recorder.start(with: s.options)
            var sawCountdown = false
            for _ in 0..<60 {
                if recorder.state.isCountdown { sawCountdown = true; break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            check("countdown shown", sawCountdown, "\(recorder.state)")
            check("menu bar shows countdown", currentStatus().hasPrefix("countdown") == true, currentStatus())
            recorder.toggle() // same as clicking Cancel / the hotkey
            for _ in 0..<50 where recorder.state != .idle { try? await Task.sleep(nanoseconds: 100_000_000) }
            check("back to idle", recorder.state == .idle, "\(recorder.state)")
            try? await Task.sleep(nanoseconds: 300_000_000)
            let after = Set((try? FileManager.default.contentsOfDirectory(atPath: app.settings.recordingsFolder.path)) ?? [])
            check("no file left behind", after.subtracting(before).isEmpty, "\(after.subtracting(before))")
            return r
        }

        let usage0 = ResourceUsage.sample()
        let ok = await recorder.startRecording(s.options)
        check("started", ok, recorder.lastError ?? "")
        guard ok else { return r }
        check("state recording", recorder.state == .recording, "\(recorder.state)")
        check("dimensions known", !s.options.mode.hasVideo || recorder.outputDimensions != nil, recorder.outputDimensions ?? "nil")

        var toneProcess: Process?
        if s.playTone, let tone {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
            p.arguments = ["-v", "0.6", tone.path]
            try? p.run()
            toneProcess = p
        }

        try? await Task.sleep(nanoseconds: 1_300_000_000)
        let status = currentStatus()
        check("menu bar shows live timer", status.hasPrefix("rec-"), status)
        check("floating controls visible", FloatingControls.shared.isVisible == app.settings.showFloatingControls)
        if s.expectBubbleVisible { check("camera bubble visible", CameraBubble.shared.isVisible) }
        await screenshot(name: "\(s.name)-screen", menuBarOnly: false)
        await screenshot(name: "\(s.name)-menubar", menuBarOnly: true)

        var maxMic: Float = -160, maxSys: Float = -160
        var samplesTaken = 0
        var cpuSamples: [Double] = []
        var memPeak: UInt64 = 0
        var elapsedWall = 1.3
        var paused = false
        var muted = false
        var lastUsage = ResourceUsage.sample()
        while elapsedWall < s.seconds + (s.pauseAfter != nil ? s.pauseFor : 0) {
            if let p = s.pauseAfter, !paused, elapsedWall >= p {
                recorder.togglePause()
                paused = true
                check("state paused", recorder.state == .paused, "\(recorder.state)")
                let t0 = recorder.elapsed
                try? await Task.sleep(nanoseconds: UInt64(s.pauseFor * 1_000_000_000))
                elapsedWall += s.pauseFor
                let frozen = abs(recorder.elapsed - t0) < 0.3
                check("timer frozen while paused", frozen, "\(t0) → \(recorder.elapsed)")
                check("menu bar shows paused", currentStatus().hasPrefix("paused") == true, currentStatus())
                recorder.togglePause()
                check("state resumed", recorder.state == .recording, "\(recorder.state)")
                continue
            }
            if let m = s.muteMicAfter, !muted, elapsedWall >= m {
                recorder.toggleMicMute()
                muted = true
                check("mic muted", recorder.micMuted)
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
            elapsedWall += 0.25
            maxMic = max(maxMic, recorder.micLevel.peakDB)
            maxSys = max(maxSys, recorder.systemLevel.peakDB)
            samplesTaken += 1
            if s.stability, samplesTaken % 20 == 0 {
                let u = ResourceUsage.sample()
                cpuSamples.append(u.cpuPercent(since: lastUsage))
                memPeak = max(memPeak, u.footprint)
                lastUsage = u
            }
        }
        let expectedDuration = recorder.elapsed
        let liveSize = recorder.fileSize
        if s.options.micEnabled && !muted {
            check("live mic meter moves", maxMic > -100, "peak \(maxMic) dB")
        }
        if s.expectSystemAudio { check("live system meter moves", maxSys > -60, "peak \(maxSys) dB") }
        if s.options.mode.hasVideo { check("file growing while recording", liveSize > 10_000, Fmt.bytes(liveSize)) }

        let stats0 = Date()
        let url = await recorder.stopRecording()
        toneProcess?.terminate()
        let finalizeSeconds = Date().timeIntervalSince(stats0)
        check("saved", url != nil, recorder.lastError ?? "")
        check("state idle after stop", recorder.state == .idle, "\(recorder.state)")
        check("menu bar back to idle", currentStatus() == "idle", currentStatus())
        check("floating controls hidden", !FloatingControls.shared.isVisible)
        check("camera bubble hidden", !CameraBubble.shared.isVisible)
        guard let url else { return r }
        r.file = url.lastPathComponent
        check("extension", url.pathExtension == s.expectExtension, url.pathExtension)
        check("in library", app.library.recording(at: url) != nil)
        check("no leftover temp files", !((try? FileManager.default.contentsOfDirectory(atPath: app.settings.recordingsFolder.path)) ?? []).contains { $0.hasPrefix(FileNaming.inProgressPrefix) })
        check("finalize fast", finalizeSeconds < max(5, expectedDuration * 0.25), String(format: "%.2fs", finalizeSeconds))

        let probe = await MediaProbe.inspect(url)
        check("duration matches timer", abs(probe.duration - expectedDuration) < 0.6,
              String(format: "file %.2fs vs timer %.2fs", probe.duration, expectedDuration))
        check("audio tracks", probe.audioTracks == s.expectAudioTracks, "\(probe.audioTracks)")
        if s.options.mode.hasVideo {
            check("has video", probe.videoTracks == 1, "\(probe.videoTracks)")
            if let h = s.expectHeight { check("height", probe.height == h, "\(probe.height ?? -1) (expected \(h))") }
            if let codec = s.expectCodec { check("codec", probe.codec == codec, probe.codec ?? "nil") }
            check("video spans recording", abs(probe.videoDuration - probe.duration) < 0.6, String(format: "video %.2fs", probe.videoDuration))
            check("frames", probe.frameCount >= Int(probe.duration * 2), "\(probe.frameCount) frames in \(String(format: "%.1f", probe.duration))s")
            if let png = await MediaProbe.frame(url, at: probe.duration / 2, saveTo: output.appendingPathComponent("\(s.name)-frame.png")) {
                check("frame not blank", png.lumaStdDev > 4, String(format: "luma σ %.1f", png.lumaStdDev))
            } else {
                check("frame extract", false)
            }
        } else {
            check("no video", probe.videoTracks == 0)
        }
        if s.expectAudioTracks > 0 {
            // With separate tracks the system audio is the last track; mixed files have one.
            let levels = await MediaProbe.audioLevels(url, trackIndex: s.expectSystemAudio ? probe.audioTracks - 1 : 0)
            if let first = levels.first {
                if s.expectSystemAudio {
                    check("recorded audio has sound", first.peakDB > -30, String(format: "peak %.1f dB, rms %.1f dB", first.peakDB, first.rmsDB))
                } else {
                    check("recorded audio not digital silence", first.peakDB > -110, String(format: "peak %.1f dB", first.peakDB))
                }
            }
            if s.muteMicAfter != nil, s.expectAudioTracks == 2 {
                let halves = await MediaProbe.audioLevels(url, trackIndex: 0, from: probe.duration - 1.6, to: probe.duration - 0.2)
                check("muted mic is silent", (halves.first?.peakDB ?? 0) < -100, String(format: "mic tail peak %.1f dB", halves.first?.peakDB ?? 0))
            }
        }
        if s.stability {
            let stats = recorder.lastStats ?? .init()
            let expected = Double(s.options.frameRate) * probe.duration
            let dropRatio = Double(stats.droppedVideoFrames) / max(1, Double(stats.videoFrames + stats.droppedVideoFrames))
            check("dropped frames < 1%", dropRatio < 0.01, "\(stats.droppedVideoFrames) dropped / \(stats.videoFrames) written (max possible \(Int(expected)))")
            check("dropped audio buffers", stats.droppedAudioBuffers == 0, "\(stats.droppedAudioBuffers)")
            let avgCPU = cpuSamples.isEmpty ? 0 : cpuSamples.reduce(0, +) / Double(cpuSamples.count)
            check("average CPU", avgCPU < 60, String(format: "%.1f%% of one core (samples %@)", avgCPU, cpuSamples.map { String(format: "%.0f", $0) }.joined(separator: ",")))
            check("memory footprint", memPeak < 600_000_000, Fmt.bytes(Int64(memPeak)))
            let rate = Double(RecorderController.size(of: url)) / max(probe.duration, 1) * 3600
            check("storage per hour (info)", true, Fmt.bytes(Int64(rate)))
            _ = usage0
        }
        return r
    }

    private func exportScenario() async -> ScenarioResult {
        var r = ScenarioResult(name: "export")
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { r.checks.append(Check(name: name, passed: ok, detail: detail)) }
        await app.library.refreshNow()
        guard let source = app.library.recordings.first(where: { $0.hasVideo && $0.title.contains("Screen Mixed") })
                ?? app.library.recordings.first(where: { $0.hasVideo }) else {
            check("source recording", false, "none"); return r
        }
        r.file = source.url.lastPathComponent
        for preset in ExportPreset.allCases where preset != .custom && preset.isAvailable(for: source) {
            let plan = ExportPlan.make(preset, custom: CustomExport(), recording: source)
            let dest = output.appendingPathComponent("export-\(preset.rawValue).\(plan.fileExtension)")
            let started = Date()
            do {
                try await MediaTranscoder().run(source: source.url, destination: dest, options: plan.options)
                let p = await MediaProbe.inspect(dest)
                let size = RecorderController.size(of: dest)
                var ok = abs(p.duration - source.duration) < 0.6
                var detail = String(format: "%@ · %.2fs · %@ · %.1fs to export", Fmt.bytes(size), p.duration, p.height.map { "\($0)p" } ?? "audio", Date().timeIntervalSince(started))
                if case .reencode(let maxH, _, _) = plan.options.video, let maxH, let h = p.height {
                    ok = ok && h <= maxH
                }
                if preset == .audioOnly { ok = ok && p.videoTracks == 0 && p.audioTracks == 1 }
                if [.small720, .tiny540, .smallHEVC1080, .compatible1080].contains(preset) {
                    ok = ok && size <= source.size
                    detail += " (original \(Fmt.bytes(source.size)))"
                }
                check(preset.rawValue, ok, detail)
            } catch {
                check(preset.rawValue, false, error.localizedDescription)
            }
        }
        // Cancelling an export must leave nothing behind.
        let t = MediaTranscoder()
        let dest = output.appendingPathComponent("export-cancelled.mp4")
        let plan = ExportPlan.make(.compatible1080, custom: CustomExport(), recording: source)
        Task { try? await Task.sleep(nanoseconds: 50_000_000); t.cancel() }
        do {
            try await t.run(source: source.url, destination: dest, options: plan.options)
            check("cancel export", true, "finished before cancel landed")
        } catch {
            check("cancel export", !FileManager.default.fileExists(atPath: dest.path), error.localizedDescription)
        }
        return r
    }

    /// Captures each screen of the UI so it can be reviewed visually.
    private func uiScenario() async -> ScenarioResult {
        var r = ScenarioResult(name: "ui")
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { r.checks.append(Check(name: name, passed: ok, detail: detail)) }
        app.showMain(.record)
        try? await Task.sleep(nanoseconds: 900_000_000)
        check("main window", await windowShot(name: "ui-record"))
        app.section = .library
        app.selectedRecording = app.library.recordings.first?.url
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        check("library", await windowShot(name: "ui-library"))
        if let rec = app.library.recordings.first(where: { $0.hasNotes }) ?? app.library.recordings.first(where: { $0.hasTranscript }) {
            app.selectedRecording = rec.url
            for tab in ["Transcript", "Notes"] {
                UserDefaults.standard.set(tab, forKey: "libraryDetailTab")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                check("\(tab.lowercased()) tab", await windowShot(name: "ui-\(tab.lowercased())"))
            }
            UserDefaults.standard.set("Details", forKey: "libraryDetailTab")
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        if let rec = app.library.recordings.first(where: { $0.hasVideo }) ?? app.library.recordings.first {
            app.selectedRecording = rec.url
            app.editing = rec
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            check("editor", await sheetShot(name: "ui-editor"))
            app.editing = nil
            try? await Task.sleep(nanoseconds: 600_000_000)
        }
        app.section = .settings
        try? await Task.sleep(nanoseconds: 700_000_000)
        check("settings", await windowShot(name: "ui-settings"))
        app.section = .record
        statusController?.togglePopover()
        try? await Task.sleep(nanoseconds: 900_000_000)
        await screenshot(name: "ui-popover", menuBarOnly: false, topRightQuarter: true)
        statusController?.closePopover()
        check("popover shot", FileManager.default.fileExists(atPath: output.appendingPathComponent("ui-popover.png").path))
        return r
    }

    // MARK: Helpers

    private func currentStatus() -> String {
        statusController?.render()
        return statusController?.renderedState ?? "nil"
    }

    private func log(_ s: String) {
        let line = "[\(Fmt.fileDate.string(from: Date()))] \(s)\n"
        FileHandle.standardError.write(line.data(using: .utf8)!)
        let url = output.appendingPathComponent("selftest.log")
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
        else { try? line.data(using: .utf8)!.write(to: url) }
    }

    private func writeReport() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try? enc.encode(report).write(to: output.appendingPathComponent("report.json"))
        var md = "# ClassRecorder self-test\n\n\(report.passed ? "✅ ALL PASSED" : "❌ FAILURES")\n\nPermissions: \(report.permissions)\n\n"
        for s in report.scenarios {
            md += "## \(s.passed ? "✅" : "❌") \(s.name) — \(String(format: "%.1f", s.seconds))s \(s.file.map { "(`\($0)`)" } ?? "")\n"
            if let w = s.warning { md += "- ⚠︎ warning: \(w)\n" }
            if let e = s.error { md += "- ⚠︎ error: \(e)\n" }
            for c in s.checks { md += "- \(c.passed ? "✓" : "✗") \(c.name)\(c.detail.isEmpty ? "" : ": \(c.detail)")\n" }
            md += "\n"
        }
        try? md.write(to: output.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
    }

    private func makeTone() -> URL? {
        let url = output.appendingPathComponent("tone.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        guard let file = try? AVAudioFile(forWriting: url, settings: format.settings) else { return nil }
        let frames = AVAudioFrameCount(48_000 * 60)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        for ch in 0..<2 {
            let p = buffer.floatChannelData![ch]
            for i in 0..<Int(frames) {
                // 440 Hz + 880 Hz, gently pulsing so it is obviously "not silence".
                let t = Double(i) / 48_000
                p[i] = Float(0.35 * sin(2 * .pi * 440 * t) + 0.15 * sin(2 * .pi * 880 * t))
            }
        }
        try? file.write(from: buffer)
        return url
    }

    private func screenshot(name: String, menuBarOnly: Bool, topRightQuarter: Bool = false) async {
        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        catch { log("screenshot \(name): \(error)"); return }
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else { return }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        let full = CGRect(x: 0, y: 0, width: CGFloat(display.width), height: CGFloat(display.height))
        var rect = full
        if menuBarOnly { rect = CGRect(x: full.width * 0.45, y: 0, width: full.width * 0.55, height: 40) }
        if topRightQuarter { rect = CGRect(x: full.width * 0.5, y: 0, width: full.width * 0.5, height: full.height * 0.6) }
        config.sourceRect = rect
        config.width = Int(rect.width * scale)
        config.height = Int(rect.height * scale)
        config.showsCursor = false
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else { return }
        MediaProbe.writePNG(image, to: output.appendingPathComponent("\(name).png"))
    }

    /// Sheets are separate windows; capture the main window's frame, which contains the sheet.
    private func sheetShot(name: String) async -> Bool {
        guard let window = AppDelegate.shared?.mainWindowForTesting, let sheet = window.attachedSheet else { return false }
        if await shot(frame: sheet.frame.union(window.frame), screen: window.screen, name: name) { return true }
        return offscreenShot(sheet, name: name)
    }

    /// Fallback when the display is asleep or locked: draw the window's views into a bitmap.
    private func offscreenShot(_ window: NSWindow, name: String) -> Bool {
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        try? data.write(to: output.appendingPathComponent("\(name)-offscreen.png"))
        log("shot \(name): used offscreen rendering")
        return true
    }

    /// Captures the main window's area of the display, including only ClassRecorder's windows.
    private func windowShot(name: String) async -> Bool {
        guard let window = AppDelegate.shared?.mainWindowForTesting, window.isVisible else {
            log("shot \(name): main window missing (delegate \(String(describing: NSApp.delegate)))"); return false
        }
        if await shot(frame: window.frame, screen: window.screen, name: name) { return true }
        return offscreenShot(window, name: name)
    }

    private func shot(frame f: CGRect, screen: NSScreen?, name: String) async -> Bool {
        guard let screen else { log("shot \(name): no screen"); return false }
        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        catch { log("shot \(name): shareable content failed: \(error)"); return false }
        let screenID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        let pid = ProcessInfo.processInfo.processIdentifier
        let mine = content.windows.filter { $0.owningApplication?.processID == pid && $0.isOnScreen }
        guard let display = content.displays.first(where: { $0.displayID == screenID }) ?? content.displays.first(where: { $0.displayID == CGMainDisplayID() }),
              !mine.isEmpty else {
            log("shot \(name): display \(String(describing: screenID)) found=\(content.displays.map(\.displayID)) my windows=\(mine.count) of \(content.windows.count)"); return false
        }
        let filter = SCContentFilter(display: display, including: mine)
        let rect = CGRect(x: f.minX - screen.frame.minX, y: screen.frame.maxY - f.maxY, width: f.width, height: f.height)
        let config = SCStreamConfiguration()
        config.sourceRect = rect
        config.width = Int(rect.width * screen.backingScaleFactor)
        config.height = Int(rect.height * screen.backingScaleFactor)
        config.showsCursor = false
        do {
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            MediaProbe.writePNG(image, to: output.appendingPathComponent("\(name).png"))
            return true
        } catch {
            log("shot \(name): capture failed: \(error)"); return false
        }
    }
}

/// Reads facts back out of a finished file.
enum MediaProbe {
    struct Info {
        var duration = 0.0
        var videoDuration = 0.0
        var videoTracks = 0
        var audioTracks = 0
        var width: Int?
        var height: Int?
        var codec: String?
        var frameCount = 0
    }

    static func inspect(_ url: URL) async -> Info {
        var info = Info()
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        info.duration = (try? await asset.load(.duration).seconds) ?? 0
        let videos = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        let audios = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        info.videoTracks = videos.count
        info.audioTracks = audios.count
        if let v = videos.first {
            let size = (try? await v.load(.naturalSize)) ?? .zero
            info.width = Int(size.width); info.height = Int(size.height)
            info.videoDuration = (try? await v.load(.timeRange).duration.seconds) ?? 0
            if let f = try? await v.load(.formatDescriptions).first { info.codec = MediaInfo.codecName(CMFormatDescriptionGetMediaSubType(f)) }
            if let reader = try? AVAssetReader(asset: asset) {
                let out = AVAssetReaderTrackOutput(track: v, outputSettings: nil)
                reader.add(out)
                reader.startReading()
                while let sb = out.copyNextSampleBuffer() { info.frameCount += CMSampleBufferGetNumSamples(sb) }
            }
        }
        return info
    }

    static func audioLevels(_ url: URL, trackIndex: Int? = nil, from: Double? = nil, to: Double? = nil) async -> [AudioUtils.Level] {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty,
              let reader = try? AVAssetReader(asset: asset) else { return [] }
        let selected = trackIndex.map { [tracks[$0]] } ?? [tracks[0]]
        if let from, let to { reader.timeRange = CMTimeRange(start: CMTime(seconds: max(0, from), preferredTimescale: 600), end: CMTime(seconds: to, preferredTimescale: 600)) }
        let out = AVAssetReaderTrackOutput(track: selected[0], outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(out)
        reader.startReading()
        var peak: Float = -160, sumPow: Double = 0, n = 0
        while let sb = out.copyNextSampleBuffer() {
            if let l = AudioUtils.level(of: sb) {
                peak = max(peak, l.peakDB)
                sumPow += pow(10, Double(l.rmsDB) / 10); n += 1
            }
        }
        let rms = n > 0 ? Float(10 * log10(max(sumPow / Double(n), 1e-16))) : -160
        return [AudioUtils.Level(rmsDB: rms, peakDB: peak)]
    }

    struct Frame { let lumaStdDev: Double }

    static func frame(_ url: URL, at seconds: Double, saveTo: URL) async -> Frame? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        guard let (cg, _) = try? await gen.image(at: CMTime(seconds: seconds, preferredTimescale: 600)) else { return nil }
        writePNG(cg, to: saveTo)
        return Frame(lumaStdDev: lumaStdDev(cg))
    }

    static func lumaStdDev(_ cg: CGImage) -> Double {
        let w = 64, h = 40
        var pixels = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 0 }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let mean = pixels.reduce(0.0) { $0 + Double($1) } / Double(pixels.count)
        let variance = pixels.reduce(0.0) { $0 + pow(Double($1) - mean, 2) } / Double(pixels.count)
        return sqrt(variance)
    }

    static func writePNG(_ cg: CGImage, to url: URL) {
        let rep = NSBitmapImageRep(cgImage: cg)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

/// CPU and memory of this process.
struct ResourceUsage {
    let cpuSeconds: Double
    let wall: Double
    let footprint: UInt64

    static func sample() -> ResourceUsage {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return ResourceUsage(cpuSeconds: cpu, wall: CACurrentMediaTime(), footprint: kr == KERN_SUCCESS ? info.phys_footprint : 0)
    }

    func cpuPercent(since earlier: ResourceUsage) -> Double {
        let dt = wall - earlier.wall
        return dt > 0 ? (cpuSeconds - earlier.cpuSeconds) / dt * 100 : 0
    }
}
