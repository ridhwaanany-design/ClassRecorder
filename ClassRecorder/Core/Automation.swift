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
    static let recordingCommands: Set<String> = ["start", "stop", "pause", "resume", "mute", "status", "devices", "permissions", "open",
                                                 "settings", "jobs", "queue", "cancel", "show"]
    static let fileCommands: Set<String> = ["list", "edit", "export", "analyze", "transcribe", "transcript", "notes",
                                            "info", "search", "rename", "delete", "languages", "system", "fixes", "whisper"]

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
        j["transcript"] = r.hasTranscript ? TranscriptFile.url(for: r.url).path : nil
        j["notes"] = r.hasNotes ? NotesFile.markdownURL(for: r.url).path : nil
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
            let limit = max(0, (args["limit"] as? Int) ?? sorted.count)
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
            if args["output"] != nil, let problem = outputProblem(dest, source: url) { return error(problem) }
            let started = Date()
            let existedBefore = FileManager.default.fileExists(atPath: dest.path)
            do {
                try await EditRenderer.render(source: url, plan: plan, destination: dest)
                var final = dest
                if replace && args["output"] == nil {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    Sidecars.trash(for: url)
                    try FileManager.default.moveItem(at: dest, to: url)
                    final = url
                }
                return ["ok": true, "file": final.path, "original_seconds": duration, "edited_seconds": (plan.outputDuration * 100).rounded() / 100,
                        "removed_seconds": (plan.removedDuration * 10).rounded() / 10, "silences_removed": removedSilences,
                        "speed": plan.speed, "render_seconds": (Date().timeIntervalSince(started) * 100).rounded() / 100,
                        "reencoded": plan.speed != 1]
            } catch {
                // Only ever clean up a file this command created.
                if !existedBefore { try? FileManager.default.removeItem(at: dest) }
                return self.error(error.localizedDescription)
            }

        case "export":
            guard let url = fileArg(args) else { return error("Give the recording's path.") }
            let presetName = (args["preset"] as? String) ?? "compatible1080"
            guard let preset = ExportPreset(rawValue: presetName), preset != .custom else {
                return error("Unknown preset. Use one of: \(ExportPreset.allCases.filter { $0 != .custom }.map(\.rawValue).joined(separator: ", ")).")
            }
            guard let rec = await scanOne(url) else { return error("Can't read \(url.path).") }
            guard preset.isAvailable(for: rec) else { return error("Preset \(presetName) doesn't apply to this recording.") }
            let plan = ExportPlan.make(preset, custom: CustomExport(), recording: rec)
            let dest = (args["output"] as? String).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                ?? FileNaming.uniqueURL(in: url.deletingLastPathComponent(), base: "\(rec.title) (\(plan.suffix))", ext: plan.fileExtension)
            if args["output"] != nil, let problem = outputProblem(dest, source: url) { return error(problem) }
            let started = Date()
            do {
                try await MediaTranscoder().run(source: url, destination: dest, options: plan.options)
                let size = RecorderController.size(of: dest)
                return ["ok": true, "file": dest.path, "size_bytes": size, "size": Fmt.bytes(size), "original_size": Fmt.bytes(rec.size),
                        "seconds": (Date().timeIntervalSince(started) * 100).rounded() / 100]
            } catch {
                return self.error(error.localizedDescription)
            }
        case "transcribe":
            guard let url = fileArg(args) else { return error("Give the recording's path.") }
            let started = Date()
            do {
                let t = try await Transcriber.transcribe(url: url, language: (args["language"] as? String) ?? UserDefaults.standard.string(forKey: "transcriptLanguage") ?? "",
                                                         secondLanguage: (args["also"] as? String) ?? UserDefaults.standard.string(forKey: "transcriptSecondLanguage") ?? "",
                                                         title: url.deletingPathExtension().lastPathComponent) { _ in }
                try TranscriptFile.save(t, for: url)
                return ["ok": true, "transcript": TranscriptFile.url(for: url).path, "lines": t.segments.count, "words": t.wordCount,
                        "quotations": t.segments.filter { TextScript.isRightToLeft($0.text) }.count, "language": t.language,
                        "engine": Transcriber.engineName, "seconds": (Date().timeIntervalSince(started) * 10).rounded() / 10]
            } catch { return self.error(error.localizedDescription) }

        case "transcript":
            guard let url = fileArg(args) else { return error("Give the recording's path.") }
            guard let t = TranscriptFile.load(for: url) else { return error("No transcript yet. Run `classrecorder transcribe \"\(url.path)\"`.") }
            let format = TranscriptFile.Format(rawValue: (args["format"] as? String) ?? "timestamps") ?? .timestamps
            return ["ok": true, "path": TranscriptFile.url(for: url).path, "format": format.rawValue, "words": t.wordCount, "content": TranscriptFile.render(t, as: format)]

        case "notes":
            guard let url = fileArg(args) else { return error("Give the recording's path.") }
            let started = Date()
            var notes = (args["make"] as? Bool) == true ? nil : NotesFile.load(for: url)
            if notes == nil, (args["only_existing"] as? Bool) == true {
                return error("No class notes yet. Use make_class_notes (or queue_in_app) to create them.")
            }
            if notes == nil {
                if let why = NotesEngine.unavailableReason { return error(why) }
                do {
                    var transcript = TranscriptFile.load(for: url)
                    if transcript == nil {
                        let t = try await Transcriber.transcribe(url: url, language: UserDefaults.standard.string(forKey: "transcriptLanguage") ?? "",
                                                                 secondLanguage: UserDefaults.standard.string(forKey: "transcriptSecondLanguage") ?? "",
                                                                 title: url.deletingPathExtension().lastPathComponent) { _ in }
                        try TranscriptFile.save(t, for: url)
                        transcript = t
                    }
                    let n = try await NotesEngine.make(media: url, transcript: transcript!, title: url.deletingPathExtension().lastPathComponent,
                                                       arabicPhrases: UserDefaults.standard.string(forKey: "transcriptSecondLanguage")?.hasPrefix("ar") == true) { _ in }
                    try NotesFile.save(n, for: url)
                    notes = n
                } catch { return self.error(error.localizedDescription) }
            }
            guard let n = notes else { return error("No notes.") }
            let withTranscript = (args["include_transcript"] as? Bool) ?? true
            var out: JSON = ["ok": true, "markdown_path": NotesFile.markdownURL(for: url).path, "title": n.title, "subject": n.subject,
                             "sections": n.sections.count, "seconds": (Date().timeIntervalSince(started) * 10).rounded() / 10]
            switch (args["format"] as? String) ?? "markdown" {
            case "json":
                let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                out["content"] = (try? enc.encode(n)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            case "html": out["content"] = NotesRenderer.html(n, interactive: false, includeTranscript: withTranscript)
            default: out["content"] = NotesRenderer.markdown(n, includeTranscript: withTranscript)
            }
            if let pdf = args["pdf"] as? String {
                let dest = URL(fileURLWithPath: (pdf as NSString).expandingTildeInPath)
                do { try await NotesPDF.write(n, to: dest, includeTranscript: withTranscript); out["pdf"] = dest.path }
                catch { out["pdf_error"] = error.localizedDescription }
            }
            return out

        case "info":
            guard let url = fileArg(args), let rec = await scanOne(url) else { return error("Give the path of a recording that exists.") }
            var j = describe(rec)
            j["ok"] = true
            if let t = TranscriptFile.load(for: url) {
                j["transcript_words"] = t.wordCount; j["transcript_lines"] = t.segments.count; j["transcript_language"] = t.language
                j["quotations"] = t.segments.filter { TextScript.isRightToLeft($0.text) }.count
            }
            if let n = NotesFile.load(for: url) {
                j["notes_title"] = n.title; j["notes_subject"] = n.subject; j["notes_topic"] = n.topic; j["notes_overview"] = n.overview
                j["notes_sections"] = n.sections.map { ["heading": $0.heading, "start": NotesRenderer.clock($0.start), "start_seconds": TranscriptFile.safeSeconds($0.start)] }
            }
            return j

        case "search":
            guard let q = (args["query"] as? String)?.trimmingCharacters(in: .whitespaces), !q.isEmpty else { return error("Give a query.") }
            let folder = (args["folder"] as? String).map { URL(fileURLWithPath: $0) } ?? recordingsFolder()
            let (items, _) = await RecordingLibrary.scan(folder: folder, cache: [:])
            let limit = max(1, (args["limit"] as? Int) ?? 20)
            var results: [JSON] = []
            for rec in items.sorted(by: { $0.createdAt > $1.createdAt }) {
                var hits: [JSON] = []
                if let t = TranscriptFile.load(for: rec.url) {
                    for seg in t.segments where seg.text.localizedCaseInsensitiveContains(q) {
                        hits.append(["time": NotesRenderer.clock(seg.start), "seconds": TranscriptFile.safeSeconds(seg.start), "text": seg.text])
                        if hits.count >= 5 { break }
                    }
                }
                let inTitle = rec.title.localizedCaseInsensitiveContains(q)
                if inTitle || !hits.isEmpty {
                    results.append(["path": rec.url.path, "title": rec.title, "title_match": inTitle, "matches": hits,
                                    "created": ISO8601DateFormatter().string(from: rec.createdAt)])
                }
                if results.count >= limit { break }
            }
            return ["ok": true, "query": q, "count": results.count, "results": results]

        case "rename":
            guard let url = fileArg(args) else { return error("Give the recording's path.") }
            guard let name = (args["name"] as? String).map(Fmt.sanitizeFilename), !name.isEmpty else { return error("Give a new name.") }
            let dest = url.deletingLastPathComponent().appendingPathComponent(name).appendingPathExtension(url.pathExtension)
            guard !FileManager.default.fileExists(atPath: dest.path) else { return error("A recording named “\(name)” already exists.") }
            do {
                try FileManager.default.moveItem(at: url, to: dest)
                Sidecars.move(from: url, to: dest)
                return ["ok": true, "path": dest.path]
            } catch { return self.error(error.localizedDescription) }

        case "delete":
            guard let url = fileArg(args) else { return error("Give the recording's path.") }
            guard (args["confirm"] as? Bool) == true else { return error("This moves the recording to the Trash. Repeat with confirm: true.") }
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                Sidecars.trash(for: url)
                return ["ok": true, "trashed": url.path, "note": "Restore it from the Trash in Finder if needed."]
            } catch { return self.error(error.localizedDescription) }

        case "fixes":
            if let heard = args["heard"] as? String, let meant = args["meant"] as? String { WordFixes.set(heard, meant) }
            if let r = args["remove"] as? String { WordFixes.remove(r) }
            var j: JSON = ["ok": true, "fixes": WordFixes.all().map { ["heard": $0.heard, "meant": $0.meant] }]
            if let url = fileArg(args) {
                do { j["lines_changed"] = try WordFixes.rewrite(transcriptOf: url) } catch { return self.error(error.localizedDescription) }
                j["note"] = "Applied to the transcript. Run make_class_notes again to refresh the notes."
            }
            return j

        case "whisper":
            if let on = args["enabled"] as? Bool { UserDefaults.standard.set(!on, forKey: "whisperDisabled") }
            if (args["uninstall"] as? Bool) == true {
                do { try WhisperModel.remove() } catch { return self.error(error.localizedDescription) }
            }
            if (args["install"] as? Bool) == true, !WhisperModel.isInstalled {
                do { try await WhisperModel.install { _ in } } catch { return self.error(error.localizedDescription) }
            }
            return whisperStatus().merging(["ok": true]) { a, _ in a }

        case "languages":
            let main = await Transcriber.supportedLanguages().map { $0.identifier(.bcp47) }.sorted()
            let second = await Transcriber.secondaryLanguages().map { $0.identifier(.bcp47) }.sorted()
            var j: JSON = ["ok": true, "transcription": main, "second_language": second, "engine": Transcriber.engineName]
            j["notes_available"] = NotesEngine.unavailableReason == nil
            if let why = NotesEngine.unavailableReason { j["notes_unavailable_reason"] = why }
            return j

        case "system":
            let folder = recordingsFolder()
            var j: JSON = ["ok": true, "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0",
                           "macos": ProcessInfo.processInfo.operatingSystemVersionString, "recordings_folder": folder.path,
                           "transcription_engine": Transcriber.engineName, "notes_available": NotesEngine.unavailableReason == nil,
                           "app_running": !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty]
            if let free = DiskSpace.available(at: folder) { j["free_space"] = Fmt.bytes(free) }
            j["whisper"] = whisperStatus()
            if let why = NotesEngine.unavailableReason { j["notes_unavailable_reason"] = why }
            return j

        default:
            return error("Unknown command \(cmd).")
        }
    }

    static func whisperStatus() -> JSON {
        ["model": WhisperModel.name, "installed": WhisperModel.isInstalled, "enabled": WhisperModel.isEnabled,
         "download_size": Fmt.bytes(WhisperModel.bytes), "engine": Transcriber.engineName,
         "note": WhisperModel.isInstalled ? "Transcripts use Whisper; Apple's recognizer still finds second-language quotations."
                                          : "Install for far better accuracy on accents and mixed-language terms (one-time download)."]
    }

    /// An explicit --output must be a new file: never a folder, never the source, never something that exists.
    static func outputProblem(_ dest: URL, source: URL) -> String? {
        do { try SafeOutput.validate(destination: dest, source: source) } catch { return error.localizedDescription }
        if FileManager.default.fileExists(atPath: dest.path) {
            return "“\(dest.lastPathComponent)” already exists. Choose a new name; nothing was changed."
        }
        return nil
    }

    /// Reads the one file asked for (following a symlink), without scanning its folder.
    static func scanOne(_ url: URL) async -> Recording? {
        let real = url.resolvingSymlinksInPath()
        guard let v = try? real.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey, .isRegularFileKey]),
              v.isRegularFile == true, let info = await MediaInfo.read(real) else { return nil }
        return Recording(url: url, title: url.deletingPathExtension().lastPathComponent, createdAt: v.creationDate ?? v.contentModificationDate ?? Date(),
                         size: Int64(v.fileSize ?? 0), duration: info.duration, width: info.width, height: info.height, videoCodec: info.codec,
                         frameRate: info.frameRate, audioTracks: info.audioTracks, bitrate: info.bitrate,
                         hasTranscript: TranscriptFile.exists(for: url), hasNotes: NotesFile.exists(for: url))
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
        let busy = app.transcripts.activeCount + app.notes.status.values.filter(\.isActive).count
        if busy > 0 { j["background_jobs"] = busy }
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
        case "show":
            guard let p = args["path"] as? String else { return Automation.error("Give the recording's path.") }
            app.selectedRecording = URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
            if let tab = (args["tab"] as? String)?.capitalized, ["Details", "Transcript", "Notes"].contains(tab) {
                UserDefaults.standard.set(tab, forKey: "libraryDetailTab")
            }
            app.showMain(.library)
            return ["ok": true]
        case "settings":
            let st = app.settings
            if let v = args["auto_transcribe"] as? Bool { st.autoTranscribe = v }
            if let v = args["auto_notes"] as? Bool { st.autoNotes = v }
            if let v = args["transcript_language"] as? String { st.transcriptLanguage = v }
            if let v = args["second_language"] as? String { st.transcriptSecondLanguage = v }
            if let v = args["notify_when_saved"] as? Bool { st.notifyWhenSaved = v }
            if let v = args["show_floating_controls"] as? Bool { st.showFloatingControls = v }
            if let v = args["countdown"] as? Int { st.options.countdownSeconds = max(0, min(10, v)) }
            if let v = args["default_mode"] as? String {
                let map: [String: CaptureMode] = ["screen": .screen, "screen-camera": .screenAndCamera, "camera": .camera, "audio": .audioOnly]
                if let m = map[v] { st.options.mode = m }
            }
            return ["ok": true, "auto_transcribe": st.autoTranscribe, "auto_notes": st.autoNotes,
                    "transcript_language": st.transcriptLanguage.isEmpty ? "same as the Mac" : st.transcriptLanguage,
                    "second_language": st.transcriptSecondLanguage.isEmpty ? "none" : st.transcriptSecondLanguage,
                    "notify_when_saved": st.notifyWhenSaved, "show_floating_controls": st.showFloatingControls,
                    "countdown": st.options.countdownSeconds, "default_mode": st.options.mode.rawValue,
                    "recordings_folder": st.recordingsFolder.path]
        case "jobs":
            var jobs: [Automation.JSON] = []
            for (url, s) in app.transcripts.status { jobs.append(["path": url.path, "kind": "transcript", "status": s.label, "active": s.isActive]) }
            for (url, s) in app.notes.status { jobs.append(["path": url.path, "kind": "notes", "status": s.label, "active": s.isActive]) }
            return ["ok": true, "jobs": jobs]
        case "queue":
            guard let p = args["path"] as? String else { return Automation.error("Give the recording's path.") }
            let url = URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
            guard FileManager.default.fileExists(atPath: url.path) else { return Automation.error("No file at \(p).") }
            let what = (args["what"] as? String) ?? "notes"
            if what == "transcript" || !TranscriptFile.exists(for: url) {
                if what != "transcript" { app.pendingNotes.insert(url) }
                app.transcripts.transcribe(url)
            } else {
                if let why = app.notes.unavailableReason { return Automation.error(why) }
                app.notes.make(url)
            }
            return ["ok": true, "queued": what, "path": url.path, "hint": "Poll get_jobs; the result is saved next to the recording."]
        case "cancel":
            guard let p = args["path"] as? String else { return Automation.error("Give the recording's path.") }
            let url = URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
            app.transcripts.cancel(url); app.notes.cancel(url); app.pendingNotes.remove(url)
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
