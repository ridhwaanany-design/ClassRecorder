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

    AI agents:
      classrecorder mcp                   run as an MCP server over stdio
      classrecorder install               put `classrecorder` on your PATH (~/.local/bin)

    Times are seconds or m:ss / h:mm:ss. Cuts without re-encoding finish in seconds.
    """

    static func start() -> Never {
        var args = Array(CommandLine.arguments.drop { $0 != "--cli" }.dropFirst())
        let command = args.isEmpty ? "help" : args.removeFirst()
        Task { @MainActor in
            let code = await run(command, args)
            exit(code)
        }
        dispatchMain()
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
            print(Automation.pretty(result))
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
    static func parse(_ command: String, _ args: [String]) -> (Automation.JSON, String?) {
        var json: Automation.JSON = [:]
        var cuts: [String] = []
        var i = 0
        func value() -> String? { i += 1; return i < args.count ? args[i] : nil }
        while i < args.count {
            let a = args[i]
            switch a {
            case "--mode": json["mode"] = value()
            case "--title": json["title"] = value()
            case "--no-mic": json["mic"] = false
            case "--mic": json["mic"] = true
            case "--no-system-audio": json["system_audio"] = false
            case "--system-audio": json["system_audio"] = true
            case "--separate-tracks": json["mix_audio"] = false
            case "--resolution": json["resolution"] = value()
            case "--fps": json["fps"] = value().flatMap { Int($0) }
            case "--codec": json["codec"] = value()
            case "--quality": json["quality"] = value()
            case "--format": json["format"] = value()
            case "--countdown": json["countdown"] = value().flatMap { Int($0) }
            case "--auto-stop": json["auto_stop_minutes"] = value().flatMap { Int($0) }
            case "--display": json["display_id"] = value().flatMap { Int($0) }
            case "--window": json["window_id"] = value().flatMap { Int($0) }
            case "--mic-id": json["microphone_id"] = value()
            case "--camera-id": json["camera_id"] = value()
            case "--no-cursor": json["cursor"] = false
            case "--highlight-clicks": json["highlight_clicks"] = true
            case "--limit": json["limit"] = value().flatMap { Int($0) }
            case "--folder": json["folder"] = value()
            case "--trim": json["trim"] = value()
            case "--cut": if let v = value() { cuts.append(v) }
            case "--remove-silence": json["remove_silence"] = true
            case "--silence-threshold": json["silence_threshold_db"] = value().flatMap { Double($0) }
            case "--min-silence": json["min_silence_seconds"] = value().flatMap { Double($0) }
            case "--speed": json["speed"] = value().flatMap { Double($0) }
            case "--output", "-o": json["output"] = value()
            case "--replace": json["replace"] = true
            case "--preset": json["preset"] = value()
            default:
                if a.hasPrefix("-") { return ([:], "Unknown option \(a). Run `classrecorder help`.") }
                if command == "open" { json["section"] = a } else { json["path"] = a }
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
    struct Tool { let name: String; let command: String; let description: String; let schema: Automation.JSON }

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
             schema: object(["limit": prop("integer", "Maximum number to return")])),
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
                guard !line.isEmpty, let msg = (try? JSONSerialization.jsonObject(with: line)) as? Automation.JSON else { continue }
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
        let method = msg["method"] as? String ?? ""
        let params = msg["params"] as? Automation.JSON ?? [:]
        guard let id else { return nil } // notification
        func ok(_ result: Automation.JSON) -> Automation.JSON { ["jsonrpc": "2.0", "id": id, "result": result] }
        switch method {
        case "initialize":
            let version = (params["protocolVersion"] as? String) ?? "2025-06-18"
            return ok(["protocolVersion": version, "capabilities": ["tools": [:]],
                       "serverInfo": ["name": "classrecorder", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"],
                       "instructions": "Control ClassRecorder, a macOS screen/camera/audio recorder for classes. Start with get_status. After stop_recording, use edit_recording to trim or remove silences."])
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
            let result = await CLI.perform(tool.command, args)
            let failed = (result["ok"] as? Bool) == false
            return ok(["content": [["type": "text", "text": Automation.pretty(result)]], "isError": failed])
        default:
            return ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]]
        }
    }
}
