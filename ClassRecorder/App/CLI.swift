import AppKit
import Foundation

/// `classrecorder` — command-line and MCP control for people and AI agents.
/// The app binary runs this when started with `--cli`.
enum CLI {
    static let usage = """
    classrecorder — control ClassRecorder from the terminal or an AI agent. Output is JSON.

    Recording (talks to the ClassRecorder app; launches it if needed):
      classrecorder start [--mode screen|screen-camera|camera|audio] [--title "Biology week 4"]
                          [--no-mic] [--no-system-audio] [--separate-tracks] [--resolution native|1440|1080|720]
                          [--fps 15|24|30|60] [--codec hevc|h264] [--quality high|standard|compact]
                          [--format mov|mp4] [--countdown N] [--auto-stop MINUTES]
                          [--display ID] [--window ID] [--mic-id ID] [--camera-id ID]
      classrecorder stop                  stop and save; prints the saved file
      classrecorder pause | resume | mute
      classrecorder status                state, elapsed time, file size, last saved file
      classrecorder devices               cameras, microphones, displays, windows (ids for start)
      classrecorder permissions
      classrecorder open [record|library|settings]

    Files (work without the app running):
      classrecorder list [--limit N] [--folder PATH]
      classrecorder analyze FILE [--silence-threshold DB] [--min-silence SECONDS]
      classrecorder edit FILE [--trim 0:30-45:00] [--cut 10:00-12:30]... [--remove-silence]
                         [--silence-threshold DB] [--min-silence SECONDS] [--speed 1.5]
                         [--output PATH] [--replace]
      classrecorder export FILE [--preset compatible1080|smallHEVC1080|small720|tiny540|audioOnly|mp4Copy] [--output PATH]

    Transcripts and class notes (on this Mac; notes need Apple Intelligence):
      classrecorder transcribe FILE [--language en-US] [--also ar-SA]
                                          write FILE's transcript (--also: a second language, e.g. Arabic quotations)
      classrecorder transcript FILE [--format text|timestamps|srt|vtt|markdown] [--json]
      classrecorder notes FILE [--make] [--format markdown|html|json] [--pdf OUT.pdf] [--no-transcript] [--json]
                                          class notes; --make writes them (transcribing first if needed)

    Library:
      classrecorder info FILE             details, transcript stats and notes outline
      classrecorder search --query WORDS  find recordings by title or by what was said
      classrecorder rename FILE --name NEW
      classrecorder delete FILE --confirm moves it (and its transcript and notes) to the Trash
      classrecorder languages | system
      classrecorder fixes [--heard clios --meant qiyas] [--remove clios] [FILE]
      classrecorder whisper [--install | --uninstall] [--on | --off]
                                      Whisper transcription: status, one-time 574 MB download, switch on/off
                                          words speech recognition mishears, fixed in every transcript
      classrecorder settings [...]        (in the app) transcription and notes settings
      classrecorder queue FILE [--what transcript|notes] | jobs | cancel FILE | show FILE [--tab notes]

    AI agents:
      classrecorder mcp                   run as an MCP server over stdio (tools, resources, prompts)
      classrecorder install               put `classrecorder` on your PATH (~/.local/bin)

    Times are seconds or m:ss / h:mm:ss. Cuts without re-encoding finish in seconds.
    """

    /// Ctrl-C (or `kill`) during a file command removes its half-written output before exiting.
    private static func cleanUpWhenInterrupted() -> [DispatchSourceSignal] {
        [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN) // the source below handles it instead
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global(qos: .userInteractive))
            source.setEventHandler {
                SafeOutput.discardAll()
                _exit(128 + number)
            }
            source.resume()
            return source
        }
    }

    static func start() -> Never {
        var args = Array(CommandLine.arguments.drop { $0 != "--cli" }.dropFirst())
        let command = args.isEmpty ? "help" : args.removeFirst()
        let interrupts = Automation.fileCommands.contains(command) ? cleanUpWhenInterrupted() : []
        Task { @MainActor in
            defer { withExtendedLifetime(interrupts) {} }
            let code = await run(command, args)
            exit(code)
        }
        // A real AppKit main run loop (not dispatchMain) so WebKit can lay out PDFs.
        NSApplication.shared.setActivationPolicy(.prohibited)
        RunLoop.main.run()
        exit(0)
    }

    @MainActor
    static func run(_ command: String, _ args: [String]) async -> Int32 {
        switch command {
        case "help", "-h", "--help":
            print(usage); return 0
        case "mcp":
            await MCPServer().serve(); return 0
        case "install":
            let r = install(); print(Automation.pretty(r)); return (r["ok"] as? Bool) == true ? 0 : 1
        default:
            let (json, problem) = parse(command, args)
            if let problem { print(Automation.pretty(Automation.error(problem))); return 2 }
            let result = await perform(command, json)
            // Text formats print as plain text so they can be piped (`classrecorder notes x.mov > notes.md`).
            if ["transcript", "notes"].contains(command), json["json"] == nil, (result["ok"] as? Bool) == true,
               let content = result["content"] as? String {
                print(content)
            } else {
                print(Automation.pretty(result))
            }
            return (result["ok"] as? Bool) == false ? 1 : 0
        }
    }

    /// Runs a command: file commands in this process, recording commands in the app.
    @MainActor
    static func perform(_ command: String, _ args: Automation.JSON) async -> Automation.JSON {
        if Automation.fileCommands.contains(command) {
            return await Automation.runFileCommand(command, args)
        }
        guard Automation.recordingCommands.contains(command) else {
            return Automation.error("Unknown command “\(command)”. Run `classrecorder help`.")
        }
        if command == "status" && NSRunningApplication.runningApplications(withBundleIdentifier: Automation.bundleID).isEmpty {
            return ["ok": true, "running": false, "state": "not running"]
        }
        let timeout: Double = command == "stop" ? 900 : (command == "start" ? 90 : 30)
        return await sendToApp(command, args, timeout: timeout)
    }

    @MainActor
    static func sendToApp(_ command: String, _ args: Automation.JSON, timeout: Double) async -> Automation.JSON {
        let id = UUID().uuidString
        var c = URLComponents()
        c.scheme = "classrecorder"
        c.host = "run"
        c.queryItems = [
            .init(name: "id", value: id), .init(name: "cmd", value: command),
            .init(name: "args", value: Automation.encode(args)), .init(name: "token", value: Automation.token),
        ]
        guard let url = c.url else { return Automation.error("Couldn't build the request.") }
        let response = Automation.responsesDirectory.appendingPathComponent("\(id).json")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Automation.bundleID)
        do {
            if let appURL {
                _ = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config)
            } else {
                _ = try await NSWorkspace.shared.open(url, configuration: config)
            }
        } catch {
            return Automation.error("Couldn't reach ClassRecorder (is it installed in /Applications?): \(error.localizedDescription)")
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let data = try? Data(contentsOf: response),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? Automation.JSON {
                try? FileManager.default.removeItem(at: response)
                return json
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return Automation.error("ClassRecorder didn't answer within \(Int(timeout)) s.")
    }

    /// Turns `--flag value` arguments into the JSON the commands take.
    static let switches: [String: (String, Bool)] = [
        "--no-mic": ("mic", false), "--mic": ("mic", true), "--no-system-audio": ("system_audio", false),
        "--system-audio": ("system_audio", true), "--separate-tracks": ("mix_audio", false), "--no-cursor": ("cursor", false),
        "--highlight-clicks": ("highlight_clicks", true), "--remove-silence": ("remove_silence", true), "--replace": ("replace", true),
        "--make": ("make", true), "--no-transcript": ("include_transcript", false), "--json": ("json", true), "--confirm": ("confirm", true),
        "--install": ("install", true), "--uninstall": ("uninstall", true), "--on": ("enabled", true), "--off": ("enabled", false),
    ]
    static let strings: [String: String] = [
        "--mode": "mode", "--title": "title", "--resolution": "resolution", "--codec": "codec", "--quality": "quality",
        "--format": "format", "--mic-id": "microphone_id", "--camera-id": "camera_id", "--folder": "folder", "--trim": "trim",
        "--output": "output", "-o": "output", "--preset": "preset", "--language": "language", "--also": "also", "--pdf": "pdf",
        "--query": "query", "-q": "query", "--name": "name", "--tab": "tab", "--what": "what", "--heard": "heard",
        "--meant": "meant", "--remove": "remove",
    ]
    static let integers: [String: String] = [
        "--fps": "fps", "--countdown": "countdown", "--auto-stop": "auto_stop_minutes", "--display": "display_id",
        "--window": "window_id", "--limit": "limit",
    ]
    static let decimals: [String: String] = ["--silence-threshold": "silence_threshold_db", "--min-silence": "min_silence_seconds", "--speed": "speed"]

    /// Turns `--flag value` arguments into the JSON the commands take. Strict: a missing or
    /// malformed value, or a second path, is an error rather than a silently different command.
    static func parse(_ command: String, _ args: [String]) -> (Automation.JSON, String?) {
        var json: Automation.JSON = [:]
        var cuts: [String] = []
        var i = 0
        func value(_ opt: String) -> (String?, String?) {
            i += 1
            guard i < args.count else { return (nil, "\(opt) needs a value.") }
            let v = args[i]
            // "--other" is an option, not a value; "-12" (a negative number) is a value.
            if v.hasPrefix("--") || (v.hasPrefix("-") && Double(v) == nil && v.count > 1) { return (nil, "\(opt) needs a value.") }
            return (v, nil)
        }
        while i < args.count {
            let a = args[i]
            if let (key, b) = switches[a] {
                json[key] = b
            } else if let key = strings[a] {
                let (v, problem) = value(a); if let problem { return ([:], problem) }
                json[key] = v
            } else if let key = integers[a] {
                let (v, problem) = value(a); if let problem { return ([:], problem) }
                guard let n = v.flatMap({ Int($0) }) else { return ([:], "\(a) needs a whole number, not “\(v ?? "")”.") }
                json[key] = n
            } else if let key = decimals[a] {
                let (v, problem) = value(a); if let problem { return ([:], problem) }
                guard let d = v.flatMap({ Double($0) }), d.isFinite else { return ([:], "\(a) needs a number, not “\(v ?? "")”.") }
                json[key] = d
            } else if a == "--cut" {
                let (v, problem) = value(a); if let problem { return ([:], problem) }
                cuts.append(v!)
            } else if a.hasPrefix("-") {
                return ([:], "Unknown option \(a). Run `classrecorder help`.")
            } else if command == "open" {
                json["section"] = a
            } else {
                if json["path"] != nil { return ([:], "Unexpected extra argument “\(a)”. Put paths with spaces in quotes.") }
                json["path"] = a
            }
            i += 1
        }
        if !cuts.isEmpty { json["cut"] = cuts }
        return (json, nil)
    }

    static func install() -> Automation.JSON {
        let bin = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin", isDirectory: true)
        let target = bin.appendingPathComponent("classrecorder")
        let exe = Bundle.main.executableURL?.path ?? "/Applications/ClassRecorder.app/Contents/MacOS/ClassRecorder"
        let script = "#!/bin/sh\n# ClassRecorder command-line tool — run `classrecorder help`.\nexec \"\(exe)\" --cli \"$@\"\n"
        do {
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try script.write(to: target, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        } catch {
            return Automation.error("Couldn't install: \(error.localizedDescription)")
        }
        let onPath = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").contains { $0 == bin.path }
        var r: Automation.JSON = ["ok": true, "installed": target.path,
                                  "mcp_command": "claude mcp add classrecorder -- \(exe) --cli mcp"]
        if !onPath { r["note"] = "Add ~/.local/bin to your PATH: echo 'export PATH=\"$HOME/.local/bin:$PATH\"' >> ~/.zshrc" }
        return r
    }
}

/// Minimal Model Context Protocol server (JSON-RPC 2.0 over stdio, one message per line).
@MainActor
final class MCPServer {
    struct Tool {
        let name: String, command: String, description: String, schema: Automation.JSON
        /// Arguments this tool always passes (e.g. read-only access).
        var fixed: Automation.JSON = [:]
    }

    static func prop(_ type: String, _ description: String, enumValues: [String]? = nil) -> Automation.JSON {
        var p: Automation.JSON = ["type": type, "description": description]
        if let enumValues { p["enum"] = enumValues }
        return p
    }

    static func object(_ props: Automation.JSON, required: [String] = []) -> Automation.JSON {
        ["type": "object", "properties": props, "required": required]
    }

    let tools: [Tool] = [
        Tool(name: "start_recording", command: "start",
             description: "Start recording. Mode: screen (online classes), screen-camera (screen + face bubble), camera (in-person class), audio (lecture audio only). The menu bar shows a red timer while recording.",
             schema: object([
                "mode": prop("string", "What to record", enumValues: ["screen", "screen-camera", "camera", "audio"]),
                "title": prop("string", "Name for the recording, e.g. 'Biology week 4'"),
                "mic": prop("boolean", "Record the microphone (default: app setting)"),
                "system_audio": prop("boolean", "Record sound from other apps such as Zoom (default: app setting)"),
                "resolution": prop("string", "Video size", enumValues: ["native", "1440", "1080", "720"]),
                "fps": prop("integer", "Frames per second: 15, 24, 30 or 60"),
                "codec": prop("string", "Video codec", enumValues: ["hevc", "h264"]),
                "quality": prop("string", "Bitrate level", enumValues: ["high", "standard", "compact"]),
                "format": prop("string", "Container", enumValues: ["mov", "mp4"]),
                "countdown": prop("integer", "Seconds of countdown before recording (default 0)"),
                "auto_stop_minutes": prop("integer", "Stop automatically after this many minutes"),
                "display_id": prop("integer", "Display to record (from list_devices)"),
                "window_id": prop("integer", "Record a single window (from list_devices)"),
             ])),
        Tool(name: "stop_recording", command: "stop", description: "Stop and save the current recording. Returns the saved file's path, duration and size.", schema: object([:])),
        Tool(name: "pause_recording", command: "pause", description: "Pause the current recording (paused time is left out of the file).", schema: object([:])),
        Tool(name: "resume_recording", command: "resume", description: "Resume a paused recording.", schema: object([:])),
        Tool(name: "toggle_mic_mute", command: "mute", description: "Mute or unmute the microphone without stopping.", schema: object([:])),
        Tool(name: "get_status", command: "status", description: "Current state (idle, countdown, recording, paused, saving), elapsed time, file size and the last saved file.", schema: object([:])),
        Tool(name: "list_devices", command: "devices", description: "Cameras, microphones, displays and windows that can be recorded, with ids.", schema: object([:])),
        Tool(name: "list_recordings", command: "list", description: "Saved recordings, newest first: path, title, date, duration, size, resolution.",
             schema: object(["limit": ["type": "integer", "minimum": 0, "description": "Maximum number to return"]])),
        Tool(name: "analyze_silence", command: "analyze", description: "Find silent stretches in a recording (fast; reads audio only).",
             schema: object(["path": prop("string", "Recording file path"),
                             "silence_threshold_db": prop("number", "Quieter than this counts as silence (default: automatic)"),
                             "min_silence_seconds": prop("number", "Only pauses at least this long (default 0.8)")], required: ["path"])),
        Tool(name: "edit_recording", command: "edit",
             description: "Trim, cut, remove silences and/or speed up a recording. Saves a new file next to it (or replaces it). Cuts are lossless and take seconds; speed changes re-encode with natural-sounding audio.",
             schema: object(["path": prop("string", "Recording file path"),
                             "trim": prop("string", "Keep only this range, e.g. '0:30-45:00'"),
                             "cut": ["type": "array", "items": ["type": "string"], "description": "Ranges to remove, e.g. ['10:00-12:30']"],
                             "remove_silence": prop("boolean", "Remove pauses"),
                             "silence_threshold_db": prop("number", "Silence threshold in dB (default: automatic)"),
                             "min_silence_seconds": prop("number", "Shortest pause to remove (default 0.8)"),
                             "speed": prop("number", "Playback speed, 0.5–3 (e.g. 1.5)"),
                             "output": prop("string", "Where to save (default: '<name> (edited)' next to the original)"),
                             "replace": prop("boolean", "Replace the original (it goes to the Trash)")], required: ["path"])),
        Tool(name: "export_recording", command: "export", description: "Compress or convert a recording with a preset.",
             schema: object(["path": prop("string", "Recording file path"),
                             "preset": prop("string", "compatible1080 = H.264 MP4 for sharing, smallHEVC1080 = smaller, small720, tiny540, audioOnly = M4A, mp4Copy = lossless MP4",
                                            enumValues: ["compatible1080", "smallHEVC1080", "small720", "tiny540", "audioOnly", "mp4Copy"]),
                             "output": prop("string", "Where to save")], required: ["path"])),
        Tool(name: "transcribe_recording", command: "transcribe",
             description: "Transcribe a recording on this Mac (Apple speech recognition, nothing uploaded). Saves '<file>.transcript.txt' (e.g. 'Biology.mov.transcript.txt') with a timestamp on every line. Optionally also listens for a second language such as Arabic quotations, written in Arabic script.",
             schema: object(["path": prop("string", "Recording file path"),
                             "language": prop("string", "Main language, BCP-47 such as en-US (default: app setting or the Mac's language)"),
                             "also": prop("string", "Second language to pick up inside the lecture, e.g. ar-SA (default: app setting)")], required: ["path"])),
        Tool(name: "get_transcript", command: "transcript",
             description: "Read a recording's transcript. 'timestamps' gives [hh:mm:ss] lines; 'text' plain paragraphs; 'srt'/'vtt' subtitles.",
             schema: object(["path": prop("string", "Recording file path"),
                             "format": prop("string", "Output format", enumValues: ["timestamps", "text", "srt", "vtt", "markdown"])], required: ["path"])),
        Tool(name: "make_class_notes", command: "notes",
             description: "Get class notes for a recording, written on this Mac by Apple Intelligence: cleaned transcript, sections with timestamps, key points, definitions, diagrams, takeaways and review questions. Set make=true to (re)write them; this transcribes first if needed and can take a few minutes for a long class. Can also save a PDF.",
             schema: object(["path": prop("string", "Recording file path"),
                             "make": prop("boolean", "Write the notes now even if they exist"),
                             "format": prop("string", "What to return", enumValues: ["markdown", "json", "html"]),
                             "pdf": prop("string", "Also save the notes as a PDF at this path"),
                             "include_transcript": prop("boolean", "Include the cleaned transcript at the end (default true)")], required: ["path"])),
        Tool(name: "get_recording", command: "info",
             description: "Everything about one recording: date, length, size, video/audio details, transcript stats and the notes outline with section timestamps.",
             schema: object(["path": prop("string", "Recording file path")], required: ["path"])),
        Tool(name: "search_recordings", command: "search",
             description: "Find recordings by title or by what was said in class (searches every transcript). Returns matching lines with timestamps.",
             schema: object(["query": prop("string", "Words to look for, e.g. 'Calvin cycle' or 'qiyas'"),
                             "limit": ["type": "integer", "minimum": 1, "description": "Maximum recordings to return (default 20)"]], required: ["query"])),
        Tool(name: "get_class_notes", command: "notes",
             description: "Read existing class notes without regenerating (fast). Use make_class_notes to create them.",
             schema: object(["path": prop("string", "Recording file path"),
                             "format": prop("string", "What to return", enumValues: ["markdown", "json", "html"]),
                             "include_transcript": prop("boolean", "Include the cleaned transcript (default true)")], required: ["path"]),
             fixed: ["only_existing": true]),
        Tool(name: "export_notes_pdf", command: "notes",
             description: "Save a recording's class notes as a beautifully laid-out PDF (makes the notes first if needed).",
             schema: object(["path": prop("string", "Recording file path"), "pdf": prop("string", "Where to save the PDF"),
                             "include_transcript": prop("boolean", "Append the cleaned transcript (default true)")], required: ["path", "pdf"])),
        Tool(name: "queue_in_app", command: "queue",
             description: "Ask the running app to transcribe or make notes in the background and return immediately. Poll get_jobs for progress.",
             schema: object(["path": prop("string", "Recording file path"),
                             "what": prop("string", "transcript, or notes (transcribes first if needed)", enumValues: ["transcript", "notes"])], required: ["path"])),
        Tool(name: "get_jobs", command: "jobs", description: "Background transcriptions and class notes in progress in the app, with progress.", schema: object([:])),
        Tool(name: "cancel_job", command: "cancel", description: "Cancel a background transcription or notes job.",
             schema: object(["path": prop("string", "Recording file path")], required: ["path"])),
        Tool(name: "rename_recording", command: "rename", description: "Rename a recording; its transcript and notes are renamed with it.",
             schema: object(["path": prop("string", "Recording file path"), "name": prop("string", "New name, without extension")], required: ["path", "name"])),
        Tool(name: "delete_recording", command: "delete",
             description: "Move a recording (and its transcript and notes) to the Trash. Requires confirm: true. Ask the user first.",
             schema: object(["path": prop("string", "Recording file path"), "confirm": prop("boolean", "Must be true")], required: ["path", "confirm"])),
        Tool(name: "get_settings", command: "settings", description: "Current transcription, notes and recording settings.", schema: object([:])),
        Tool(name: "update_settings", command: "settings",
             description: "Change settings: automatic transcripts/notes, transcript languages (e.g. second_language 'ar-SA' for Arabic quotations), countdown, default mode.",
             schema: object(["auto_transcribe": prop("boolean", "Transcribe every new recording"),
                             "auto_notes": prop("boolean", "Make class notes after every transcript"),
                             "transcript_language": prop("string", "Main language, BCP-47 (empty = the Mac's language)"),
                             "second_language": prop("string", "Also listen for this language, e.g. ar-SA (empty = off)"),
                             "countdown": prop("integer", "Seconds of countdown before recording"),
                             "default_mode": prop("string", "Default recording mode", enumValues: ["screen", "screen-camera", "camera", "audio"]),
                             "notify_when_saved": prop("boolean", "Notification when a recording is saved"),
                             "show_floating_controls": prop("boolean", "Floating pause/stop controls while recording")])),
        Tool(name: "word_fixes", command: "fixes",
             description: "Teach transcription how to spell words it mishears (e.g. heard 'clios' meant 'qiyas'). Fixes apply to every new transcript; give path to also fix an existing one. With no arguments, lists the fixes.",
             schema: object(["heard": prop("string", "What speech recognition writes"), "meant": prop("string", "What it should be"),
                             "remove": prop("string", "Remove the fix for this heard text"),
                             "path": prop("string", "Also re-apply all fixes to this recording's transcript")])),
        Tool(name: "transcription_engine", command: "whisper",
             description: "Whisper (large-v3-turbo, runs on this Mac) gives far more accurate transcripts than Apple's recognizer for accents and lectures mixing English with Arabic or other languages. Shows its status; install downloads it once (574 MB, takes a few minutes); enabled switches it on or off.",
             schema: object(["install": prop("boolean", "Download and install the Whisper model"), "uninstall": prop("boolean", "Delete the model"),
                             "enabled": prop("boolean", "Use Whisper for new transcripts when installed")])),
        Tool(name: "list_languages", command: "languages", description: "Languages available for transcripts and second-language quotations, and whether class notes (Apple Intelligence) are available.", schema: object([:])),
        Tool(name: "system_info", command: "system", description: "App version, macOS, recordings folder, free space, engines, and whether the app is running.", schema: object([:])),
        Tool(name: "show_recording", command: "show", description: "Open a recording in the app's library, on the Details, Transcript or Notes tab.",
             schema: object(["path": prop("string", "Recording file path"), "tab": prop("string", "Which tab", enumValues: ["details", "transcript", "notes"])], required: ["path"])),
        Tool(name: "open_app", command: "open", description: "Show the ClassRecorder window.",
             schema: object(["section": prop("string", "Which screen", enumValues: ["record", "library", "settings"])])),
    ]

    func serve() async {
        let input = FileHandle.standardInput
        var buffer = Data()
        while true {
            let chunk = input.availableData
            if chunk.isEmpty { return } // stdin closed
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                guard !line.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) else { continue }
                guard let msg = (try? JSONSerialization.jsonObject(with: line)) as? Automation.JSON else {
                    send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error: not a JSON object"]])
                    continue
                }
                if let reply = await handle(msg) { send(reply) }
            }
        }
    }

    private func send(_ json: Automation.JSON) {
        guard var data = try? JSONSerialization.data(withJSONObject: json, options: [.withoutEscapingSlashes]) else { return }
        data.append(0x0A)
        FileHandle.standardOutput.write(data)
    }

    func handle(_ msg: Automation.JSON) async -> Automation.JSON? {
        let id = msg["id"]
        guard msg["jsonrpc"] as? String == "2.0", let method = msg["method"] as? String else {
            return ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": -32600, "message": "Invalid request: needs jsonrpc \"2.0\" and a method"]]
        }
        let params = msg["params"] as? Automation.JSON ?? [:]
        guard let id else { return nil } // notification
        func ok(_ result: Automation.JSON) -> Automation.JSON { ["jsonrpc": "2.0", "id": id, "result": result] }
        switch method {
        case "initialize":
            // Answer with the requested version only if supported; otherwise our latest.
            let supported = ["2025-06-18", "2025-03-26", "2024-11-05"]
            let requested = params["protocolVersion"] as? String ?? ""
            let version = supported.contains(requested) ? requested : supported[0]
            return ok(["protocolVersion": version, "capabilities": ["tools": [:], "resources": [:], "prompts": [:]],
                       "serverInfo": ["name": "classrecorder", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"],
                       "instructions": """
                       Control ClassRecorder, a macOS recorder for classes (screen, camera, audio) with on-device transcripts and class notes.
                       Recording: start_recording, pause/resume, stop_recording, get_status. Library: list_recordings, search_recordings (searches what was said), get_recording.
                       Study: transcribe_recording, get_transcript, make_class_notes (Apple Intelligence on this Mac; minutes for a long class), get_class_notes, export_notes_pdf.
                       For long jobs prefer queue_in_app then get_jobs. Editing: analyze_silence, edit_recording, export_recording. Never delete without asking the user.
                       Transcripts and notes are also readable as resources.
                       """])
        case "ping":
            return ok([:])
        case "tools/list":
            return ok(["tools": tools.map { ["name": $0.name, "description": $0.description, "inputSchema": $0.schema] }])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? Automation.JSON ?? [:]
            guard let tool = tools.first(where: { $0.name == name }) else {
                return ["jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": "Unknown tool \(name)"]]
            }
            let result = await CLI.perform(tool.command, args.merging(tool.fixed) { _, f in f })
            let failed = (result["ok"] as? Bool) == false
            return ok(["content": [["type": "text", "text": Automation.pretty(result)]], "isError": failed])
        case "resources/list":
            return ok(["resources": await resources()])
        case "resources/templates/list":
            return ok(["resourceTemplates": [
                ["uriTemplate": "classrecorder://transcript/{path}", "name": "Transcript", "mimeType": "text/plain", "description": "A recording's timestamped transcript (path percent-encoded)"],
                ["uriTemplate": "classrecorder://notes/{path}", "name": "Class notes", "mimeType": "text/markdown", "description": "A recording's class notes in Markdown"],
            ]])
        case "resources/read":
            guard let uri = params["uri"] as? String, let (kind, url) = Self.parse(uri) else {
                return ["jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": "Unknown resource"]]
            }
            if kind == "transcript", let t = TranscriptFile.load(for: url) {
                return ok(["contents": [["uri": uri, "mimeType": "text/plain", "text": TranscriptFile.serialize(t)]]])
            }
            if kind == "notes", let n = NotesFile.load(for: url) {
                return ok(["contents": [["uri": uri, "mimeType": "text/markdown", "text": NotesRenderer.markdown(n)]]])
            }
            return ["jsonrpc": "2.0", "id": id, "error": ["code": -32002, "message": "Not found: \(uri)"]]
        case "prompts/list":
            return ok(["prompts": Self.prompts.map { ["name": $0.name, "description": $0.description,
                                                     "arguments": [["name": "path", "description": "Recording file path", "required": $0.name != "revision_plan"]]] }])
        case "prompts/get":
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: String] ?? [:]
            guard let p = Self.prompts.first(where: { $0.name == name }) else {
                return ["jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": "Unknown prompt \(name)"]]
            }
            var material = ""
            if let path = args["path"] {
                let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                material = NotesFile.load(for: url).map { NotesRenderer.markdown($0) }
                    ?? TranscriptFile.load(for: url).map { TranscriptFile.serialize($0) }
                    ?? "(No transcript yet: call transcribe_recording first.)"
            } else {
                let (items, _) = await RecordingLibrary.scan(folder: Automation.recordingsFolder(), cache: [:])
                material = items.sorted { $0.createdAt > $1.createdAt }.prefix(20).map {
                    "- \($0.title) — \(Fmt.listDate.string(from: $0.createdAt)), \(Fmt.duration($0.duration))\($0.hasNotes ? ", has notes" : "")"
                }.joined(separator: "\n")
            }
            return ok(["description": p.description, "messages": [["role": "user", "content": ["type": "text", "text": p.text + "\n\n" + material]]]])
        default:
            return ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]]
        }
    }

    struct PromptDef { let name: String; let description: String; let text: String }

    static let prompts: [PromptDef] = [
        .init(name: "study_guide", description: "Turn a class into a study guide with flashcards",
              text: "Using these class notes, make a study guide: a one-paragraph summary, the key ideas as a numbered list, and 10 flashcards (question / answer). Keep any Arabic text exactly as written and cite timestamps."),
        .init(name: "quiz_me", description: "Quiz me on a class, one question at a time",
              text: "Quiz me on this class. Ask one question at a time, wait for my answer, tell me if I'm right with a short explanation and the timestamp to rewatch, then continue. Start easy and get harder."),
        .init(name: "summarize_class", description: "A short summary of a class with timestamps",
              text: "Summarise this class in under 200 words for a student who missed it, with the 3–5 most important moments and their timestamps."),
        .init(name: "revision_plan", description: "A revision plan across recent classes",
              text: "Here are my recent class recordings. Suggest a one-week revision plan: what to review each day, in what order, and why. Use get_class_notes for any class you need details on."),
    ]

    private func resources() async -> [Automation.JSON] {
        let (items, _) = await RecordingLibrary.scan(folder: Automation.recordingsFolder(), cache: [:])
        var out: [Automation.JSON] = []
        for r in items.sorted(by: { $0.createdAt > $1.createdAt }).prefix(200) {
            let enc = r.url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? r.url.path
            if r.hasTranscript { out.append(["uri": "classrecorder://transcript\(enc)", "name": "\(r.title) — transcript", "mimeType": "text/plain"]) }
            if r.hasNotes { out.append(["uri": "classrecorder://notes\(enc)", "name": "\(r.title) — class notes", "mimeType": "text/markdown"]) }
        }
        return out
    }

    static func parse(_ uri: String) -> (String, URL)? {
        for kind in ["transcript", "notes"] {
            let prefix = "classrecorder://\(kind)"
            if uri.hasPrefix(prefix), let path = String(uri.dropFirst(prefix.count)).removingPercentEncoding, !path.isEmpty {
                return (kind, URL(fileURLWithPath: path.hasPrefix("/") ? path : "/" + path))
            }
        }
        return nil
    }
}
