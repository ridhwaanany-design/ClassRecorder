@preconcurrency import AVFoundation
import AppKit

/// Everything an AI agent (or a script) can do with ClassRecorder.
///
/// One command set, three front ends: the `classrecorder` CLI, the MCP server (`classrecorder mcp`)
/// and the `classrecorder://` URL scheme. Recording commands run inside the app (it owns the
/// permissions); file commands (list, edit, export, analyze) run wherever they are called.
enum Automation {
    typealias JSON = [String: Any]

    static let bundleID = "com.ridhwaanany.classrecorder"
    static let recordingCommands: Set<String> = ["start", "stop", "pause", "resume", "mute", "status", "devices", "permissions", "open"]
    static let fileCommands: Set<String> = ["list", "edit", "export", "analyze"]

    static var directory: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClassRecorder/automation", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return d
    }

    static var responsesDirectory: URL {
        let d = directory.appendingPathComponent("responses", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static var statusURL: URL { directory.appendingPathComponent("status.json") }

    /// Shared secret: automation URLs must carry it, so a web page can't start a recording.
    static var token: String {
        let url = directory.appendingPathComponent("token")
        if let t = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), t.count >= 32 { return t }
        let t = (0..<4).map { _ in UUID().uuidString.replacingOccurrences(of: "-", with: "") }.joined()
        FileManager.default.createFile(atPath: url.path, contents: Data(t.utf8), attributes: [.posixPermissions: 0o600])
        return t
    }

    // MARK: Encoding helpers

    static func encode(_ json: JSON) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])) ?? Data("{}".utf8)
        return data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ s: String) -> JSON? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        guard let data = Data(base64Encoded: b) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? JSON
    }

    /// Floating-point values print as 4.93, not 4.9299999999999997 (Ints and Bools untouched).
    static func tidy(_ value: Any) -> Any {
        switch value {
        case let n as NSNumber where CFGetTypeID(n) == CFNumberGetTypeID() && CFNumberIsFloatType(n):
            return n.doubleValue.isFinite ? NSDecimalNumber(string: String(format: "%.3f", n.doubleValue)) : NSNull()
        case let dict as [String: Any]: return dict.mapValues(tidy)
        case let arr as [Any]: return arr.map(tidy)
        default: return value
        }
    }

    static func pretty(_ json: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: tidy(json), options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    /// "90", "1:30", "01:01:30", "90.5s" → seconds.
    static func parseTime(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        guard var s = (value as? String)?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if s.hasSuffix("s") { s.removeLast() }
        let parts = s.split(separator: ":").map { Double($0) }
        guard !parts.contains(where: { $0 == nil }) else { return nil }
        return parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
    }

    /// "1:00-2:30" → (60, 150).
    static func parseRange(_ value: Any?) -> EditPlan.Range? {
        if let arr = value as? [Any], arr.count == 2, let a = parseTime(arr[0]), let b = parseTime(arr[1]) {
            return EditPlan.Range(start: min(a, b), end: max(a, b))
        }
        guard let s = value as? String else { return nil }
        let bits = s.split(separator: "-", maxSplits: 1).map(String.init)
        guard bits.count == 2, let a = parseTime(bits[0]), let b = parseTime(bits[1]) else { return nil }
        return EditPlan.Range(start: min(a, b), end: max(a, b))
    }

    static func describe(_ r: Recording) -> JSON {
        var j: JSON = [
            "path": r.url.path, "title": r.title, "created": ISO8601DateFormatter().string(from: r.createdAt),
            "duration_seconds": (r.duration * 100).rounded() / 100, "duration": Fmt.clock(r.duration),
            "size_bytes": r.size, "size": Fmt.bytes(r.size), "kind": r.hasVideo ? "video" : "audio",
            "audio_tracks": r.audioTracks,
        ]
        if let w = r.width, let h = r.height { j["width"] = w; j["height"] = h }
        if let c = r.videoCodec { j["codec"] = c }
        return j
    }

    static func error(_ message: String) -> JSON { ["ok": false, "error": message] }

    // MARK: File commands (no permissions needed; run in the CLI or the app)

    static func recordingsFolder() -> URL {
        // The CLI runs from the app's own binary, so it shares the app's preferences domain.
        if let path = UserDefaults.standard.string(forKey: "recordingsFolder") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return SettingsStore.defaultFolder
    }

    static func runFileCommand(_ cmd: String, _ args: JSON) async -> JSON {
        switch cmd {
        case "list":
            let folder = (args["folder"] as? String).map { URL(fileURLWithPath: $0) } ?? recordingsFolder()
            let (items, _) = await RecordingLibrary.scan(folder: folder, cache: [:])
            let sorted = items.sorted { $0.createdAt > $1.createdAt }
            let limit = (args["limit"] as? Int) ?? sorted.count
            return ["ok": true, "folder": folder.path, "count": sorted.count, "recordings": sorted.prefix(limit).map(describe)]

        case "analyze":
            guard let url = fileArg(args) else { return error("Give the recording's path.") }
            let asset = AVURLAsset(url: url)
            do {
                let started = Date()
                let env = try await AudioEnvelope.analyze(asset)
                let threshold = (args["silence_threshold_db"] as? Double).map(Float.init) ?? env.suggestedThreshold
                let minSilence = (args["min_silence_seconds"] as? Double) ?? 0.8
                let silences = env.silences(threshold: threshold, minimumSilence: minSilence)
                let total = silences.reduce(0) { $0 + $1.duration }
                return ["ok": true, "path": url.path, "duration_seconds": env.duration, "threshold_db": threshold,
                        "silences": silences.prefix(500).map { ["start": ($0.start * 100).rounded() / 100, "end": ($0.end * 100).rounded() / 100] },
                        "silence_count": silences.count, "silence_seconds": (total * 10).rounded() / 10,
                        "analysis_seconds": (Date().timeIntervalSince(started) * 100).rounded() / 100]
            } catch {
                return self.error(error.localizedDescription)
            }

        case "edit":
            guard let url = fileArg(args) else { return error("Give the recording's path.") }
            let asset = AVURLAsset(url: url)
            guard let duration = try? await asset.load(.duration).seconds, duration > 0 else { return error("Can't read \(url.path).") }
            var plan = EditPlan(sourceDuration: duration)
            if let trim = args["trim"] {
                guard let r = parseRange(trim) else { return error("trim must look like \"0:30-45:00\" or [30, 2700].") }
                plan.trim(start: r.start, end: r.end)
            }
            var cuts: [Any] = []
            if let c = args["cut"] as? [Any] { cuts = (c.first is [Any] || c.first is String) ? c : [c] }
            else if let c = args["cut"] as? String { cuts = [c] }
            for c in cuts {
                guard let r = parseRange(c) else { return error("Each cut must look like \"10:00-12:30\" or [600, 750].") }
                plan.cut(start: r.start, end: r.end)
            }
            var removedSilences = 0
            if (args["remove_silence"] as? Bool) == true {
                guard let env = try? await AudioEnvelope.analyze(asset) else { return error("Couldn't read the audio.") }
                let threshold = (args["silence_threshold_db"] as? Double).map(Float.init) ?? env.suggestedThreshold
                let s = env.silences(threshold: threshold, minimumSilence: (args["min_silence_seconds"] as? Double) ?? 0.8)
                removedSilences = s.count
                plan.cut(s)
            }
            if let speed = args["speed"] as? Double {
                guard (0.5...3).contains(speed) else { return error("speed must be between 0.5 and 3.") }
                plan.speed = speed
            }
            guard !plan.isIdentity else { return error("No edits given (use trim, cut, remove_silence or speed).") }
            guard plan.keptDuration > 0 else { return error("Those edits remove everything.") }
            let replace = (args["replace"] as? Bool) == true
            let folder = url.deletingLastPathComponent()
            let dest: URL
            if let out = args["output"] as? String { dest = URL(fileURLWithPath: (out as NSString).expandingTildeInPath) }
            else if replace { dest = folder.appendingPathComponent(".edit-\(UUID().uuidString.prefix(6)).\(url.pathExtension)") }
            else { dest = FileNaming.uniqueURL(in: folder, base: url.deletingPathExtension().lastPathComponent + " (edited)", ext: url.pathExtension) }
            let started = Date()
            do {
                try await EditRenderer.render(source: url, plan: plan, destination: dest)
                var final = dest
                if replace && args["output"] == nil {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    try FileManager.default.moveItem(at: dest, to: url)
                    final = url
                }
                return ["ok": true, "file": final.path, "original_seconds": duration, "edited_seconds": (plan.outputDuration * 100).rounded() / 100,
                        "removed_seconds": (plan.removedDuration * 10).rounded() / 10, "silences_removed": removedSilences,
                        "speed": plan.speed, "render_seconds": (Date().timeIntervalSince(started) * 100).rounded() / 100,
                        "reencoded": plan.speed != 1]
            } catch {
                try? FileManager.default.removeItem(at: dest)
                return self.error(error.localizedDescription)
            }

        case "export":
            guard let url = fileArg(args) else { return error("Give the recording's path.") }
            let presetName = (args["preset"] as? String) ?? "compatible1080"
            guard let preset = ExportPreset(rawValue: presetName), preset != .custom else {
                return error("Unknown preset. Use one of: \(ExportPreset.allCases.filter { $0 != .custom }.map(\.rawValue).joined(separator: ", ")).")
            }
            let (items, _) = await RecordingLibrary.scan(folder: url.deletingLastPathComponent(), cache: [:])
            guard let rec = items.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) else { return error("Can't read \(url.path).") }
            guard preset.isAvailable(for: rec) else { return error("Preset \(presetName) doesn't apply to this recording.") }
            let plan = ExportPlan.make(preset, custom: CustomExport(), recording: rec)
            let dest = (args["output"] as? String).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                ?? FileNaming.uniqueURL(in: url.deletingLastPathComponent(), base: "\(rec.title) (\(plan.suffix))", ext: plan.fileExtension)
            let started = Date()
            do {
                try await MediaTranscoder().run(source: url, destination: dest, options: plan.options)
                let size = RecorderController.size(of: dest)
                return ["ok": true, "file": dest.path, "size_bytes": size, "size": Fmt.bytes(size), "original_size": Fmt.bytes(rec.size),
                        "seconds": (Date().timeIntervalSince(started) * 100).rounded() / 100]
            } catch {
                return self.error(error.localizedDescription)
            }
        default:
            return error("Unknown command \(cmd).")
        }
    }

    private static func fileArg(_ args: JSON) -> URL? {
        guard let p = (args["path"] ?? args["file"]) as? String, !p.isEmpty else { return nil }
        let url = URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

/// The app side: receives `classrecorder://` commands and publishes a status file.
@MainActor
final class AutomationServer {
    static let shared = AutomationServer()
    private var timer: Timer?
    private var lastStatus = ""
    private(set) var handledURL = false

    func start(app: AppModel) {
        _ = Automation.token
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.publishStatus(app) }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        publishStatus(app)
    }

    func status(_ app: AppModel) -> Automation.JSON {
        let r = app.recorder
        var j: Automation.JSON = [
            "ok": true, "running": true, "state": Self.stateName(r.state), "elapsed_seconds": (r.elapsed * 10).rounded() / 10,
            "elapsed": Fmt.clock(r.elapsed), "mic_muted": r.micMuted, "recordings_folder": app.settings.recordingsFolder.path,
        ]
        if case .finishing(let p) = r.state { j["saving_progress"] = p }
        if let o = r.activeOptions { j["mode"] = o.mode.rawValue; j["title"] = o.title; j["sources"] = o.sourceSummary }
        if r.state.isCapturing { j["file_size_bytes"] = r.fileSize }
        if let d = r.outputDimensions { j["dimensions"] = d }
        if let s = r.lastSaved { j["last_saved"] = s.path }
        if let e = r.lastError { j["last_error"] = e }
        if let w = r.warning { j["warning"] = w }
        return j
    }

    static func stateName(_ s: RecorderController.State) -> String {
        switch s {
        case .idle: return "idle"
        case .preparing: return "starting"
        case .countdown: return "countdown"
        case .recording: return "recording"
        case .paused: return "paused"
        case .finishing: return "saving"
        }
    }

    private func publishStatus(_ app: AppModel) {
        var j = status(app)
        j["updated"] = ISO8601DateFormatter().string(from: Date())
        j["pid"] = ProcessInfo.processInfo.processIdentifier
        let text = Automation.pretty(j)
        guard text != lastStatus else { return }
        lastStatus = text
        try? text.write(to: Automation.statusURL, atomically: true, encoding: .utf8)
    }

    /// classrecorder://run?id=…&cmd=start&args=<base64url JSON>&token=…
    func handle(_ url: URL, app: AppModel) {
        guard url.scheme == "classrecorder" else { return }
        handledURL = true
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func q(_ name: String) -> String? { items.first { $0.name == name }?.value }
        let id = q("id").flatMap { $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } ? $0 : nil }
        guard q("token") == Automation.token else {
            NSLog("ClassRecorder: rejected automation URL without a valid token")
            if let id { respond(id, Automation.error("Invalid automation token.")) }
            return
        }
        let cmd = q("cmd") ?? url.host ?? ""
        let args = q("args").flatMap(Automation.decode) ?? [:]
        Task {
            let result = await run(cmd, args, app: app)
            if let id { respond(id, result) }
        }
    }

    private func respond(_ id: String, _ json: Automation.JSON) {
        let url = Automation.responsesDirectory.appendingPathComponent("\(id).json")
        try? Automation.pretty(json).write(to: url, atomically: true, encoding: .utf8)
    }

    func run(_ cmd: String, _ args: Automation.JSON, app: AppModel) async -> Automation.JSON {
        let r = app.recorder
        switch cmd {
        case "status":
            return status(app)
        case "start":
            guard r.state == .idle else { return Automation.error("Already \(Self.stateName(r.state)). Stop first.") }
            var o = app.settings.options
            if let m = args["mode"] as? String {
                let map: [String: CaptureMode] = ["screen": .screen, "screen-camera": .screenAndCamera, "screenAndCamera": .screenAndCamera,
                                                  "camera": .camera, "audio": .audioOnly, "audioOnly": .audioOnly, "audio-only": .audioOnly]
                guard let mode = map[m] else { return Automation.error("mode must be screen, screen-camera, camera or audio.") }
                o.mode = mode
            }
            o.title = (args["title"] as? String) ?? ""
            if let v = args["mic"] as? Bool { o.micEnabled = v }
            if let v = args["system_audio"] as? Bool { o.systemAudioEnabled = v }
            if let v = args["mix_audio"] as? Bool { o.mixAudioTracks = v }
            if let v = args["cursor"] as? Bool { o.showCursor = v }
            if let v = args["highlight_clicks"] as? Bool { o.highlightClicks = v }
            if let v = args["fps"] as? Int { o.frameRate = [15, 24, 30, 60].contains(v) ? v : 30 }
            if let v = args["codec"] as? String { o.codec = v.lowercased().contains("264") ? .h264 : .hevc }
            if let v = args["quality"] as? String, let q = QualityOption(rawValue: v) { o.quality = q }
            if let v = args["format"] as? String, let c = OutputContainer(rawValue: v) { o.container = c }
            if let v = args["resolution"] as? String {
                o.resolution = ["native": .native, "1440": .p1440, "1440p": .p1440, "1080": .p1080, "1080p": .p1080, "720": .p720, "720p": .p720][v] ?? o.resolution
            }
            if let v = args["display_id"] as? Int { o.displayID = UInt32(v); o.screenSource = .display }
            if let v = args["window_id"] as? Int { o.windowID = UInt32(v); o.screenSource = .window }
            o.countdownSeconds = (args["countdown"] as? Int) ?? 0
            o.autoStopMinutes = (args["auto_stop_minutes"] as? Int) ?? o.autoStopMinutes
            if let v = args["microphone_id"] as? String { o.micDeviceID = v }
            if let v = args["camera_id"] as? String { o.cameraDeviceID = v }
            let ok = await r.startRecording(o)
            var j = status(app)
            j["ok"] = ok
            if !ok { j["error"] = r.lastError ?? "Could not start." }
            return j
        case "stop":
            guard r.state.isCapturing || r.state == .preparing || r.state.isCountdown else {
                return Automation.error("Not recording (state: \(Self.stateName(r.state))).")
            }
            let url = await r.stopRecording()
            guard let url else { return ["ok": r.lastError == nil, "state": "idle", "error": r.lastError ?? "Cancelled before recording started."] }
            await app.library.refreshNow()
            if let rec = app.library.recording(at: url) { return ["ok": true, "recording": Automation.describe(rec)] }
            return ["ok": true, "file": url.path]
        case "pause":
            guard r.state == .recording else { return Automation.error("Not recording.") }
            r.togglePause(); return status(app)
        case "resume":
            guard r.state == .paused else { return Automation.error("Not paused.") }
            r.togglePause(); return status(app)
        case "mute":
            guard r.state.isCapturing else { return Automation.error("Not recording.") }
            r.toggleMicMute(); return status(app)
        case "permissions":
            app.permissions.refresh()
            await app.permissions.probeScreenAccess()
            return ["ok": true, "screen": "\(app.permissions.screen)", "microphone": "\(app.permissions.microphone)", "camera": "\(app.permissions.camera)"]
        case "devices":
            app.devices.refreshDevices()
            await app.devices.refreshScreens()
            return ["ok": true,
                    "cameras": app.devices.cameras.map { ["id": $0.uniqueID, "name": $0.localizedName] },
                    "microphones": app.devices.microphones.map { ["id": $0.uniqueID, "name": $0.localizedName] },
                    "displays": app.devices.displays.map { ["id": Int($0.id), "name": $0.name, "width": $0.pixelWidth, "height": $0.pixelHeight] },
                    "windows": app.devices.windows.map { ["id": Int($0.id), "app": $0.appName, "title": $0.title] }]
        case "open":
            let section = AppSection(rawValue: (args["section"] as? String) ?? "record") ?? .record
            app.showMain(section)
            return ["ok": true]
        default:
            if Automation.fileCommands.contains(cmd) {
                let result = await Automation.runFileCommand(cmd, args)
                await app.library.refreshNow()
                return result
            }
            return Automation.error("Unknown command \(cmd).")
        }
    }
}
