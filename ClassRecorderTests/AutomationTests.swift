@preconcurrency import AVFoundation
import XCTest
@testable import ClassRecorder

final class AutomationParsingTests: XCTestCase {
    func testParseTimeAndRange() {
        XCTAssertEqual(Automation.parseTime("90"), 90)
        XCTAssertEqual(Automation.parseTime("1:30"), 90)
        XCTAssertEqual(Automation.parseTime("01:01:30"), 3690)
        XCTAssertEqual(Automation.parseTime("12.5s"), 12.5)
        XCTAssertEqual(Automation.parseTime(42), 42)
        XCTAssertNil(Automation.parseTime("abc"))
        XCTAssertEqual(Automation.parseRange("0:30-45:00"), EditPlan.Range(start: 30, end: 2700))
        XCTAssertEqual(Automation.parseRange([600, 300]), EditPlan.Range(start: 300, end: 600))
        XCTAssertNil(Automation.parseRange("10:00"))
    }

    func testURLPayloadRoundTrip() {
        let j: Automation.JSON = ["title": "Biology / week 4 ✓", "mic": false, "fps": 60]
        let back = Automation.decode(Automation.encode(j))!
        XCTAssertEqual(back["title"] as? String, "Biology / week 4 ✓")
        XCTAssertEqual(back["mic"] as? Bool, false)
        XCTAssertEqual(back["fps"] as? Int, 60)
        XCTAssertFalse(Automation.encode(j).contains("+") || Automation.encode(j).contains("/"), "URL-safe")
    }

    func testCLIArgumentParsing() {
        let (start, e1) = CLI.parse("start", ["--mode", "screen-camera", "--title", "Fiqh 3", "--no-mic", "--fps", "60", "--auto-stop", "90"])
        XCTAssertNil(e1)
        XCTAssertEqual(start["mode"] as? String, "screen-camera")
        XCTAssertEqual(start["title"] as? String, "Fiqh 3")
        XCTAssertEqual(start["mic"] as? Bool, false)
        XCTAssertEqual(start["fps"] as? Int, 60)
        XCTAssertEqual(start["auto_stop_minutes"] as? Int, 90)
        let (edit, e2) = CLI.parse("edit", ["/tmp/a.mov", "--cut", "1:00-2:00", "--cut", "5:00-6:00", "--remove-silence", "--speed", "1.5"])
        XCTAssertNil(e2)
        XCTAssertEqual(edit["path"] as? String, "/tmp/a.mov")
        XCTAssertEqual(edit["cut"] as? [String], ["1:00-2:00", "5:00-6:00"])
        XCTAssertEqual(edit["speed"] as? Double, 1.5)
        XCTAssertEqual(CLI.parse("start", ["--bogus"]).1?.contains("Unknown option"), true)
    }

    func testTokenIsStableAndPrivate() throws {
        let a = Automation.token, b = Automation.token
        XCTAssertEqual(a, b)
        XCTAssertGreaterThanOrEqual(a.count, 32)
        let perms = try FileManager.default.attributesOfItem(atPath: Automation.directory.appendingPathComponent("token").path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)
    }
}

@MainActor
final class MCPTests: XCTestCase {
    func testInitializeAndToolList() async {
        let server = MCPServer()
        let initReply = await server.handle(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]])
        let result = initReply?["result"] as? Automation.JSON
        XCTAssertEqual(result?["protocolVersion"] as? String, "2025-06-18")
        XCTAssertNotNil((result?["capabilities"] as? Automation.JSON)?["tools"])
        let note = await server.handle(["jsonrpc": "2.0", "method": "notifications/initialized"])
        XCTAssertNil(note, "notifications get no reply")
        let list = await server.handle(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let tools = ((list?["result"] as? Automation.JSON)?["tools"] as? [Automation.JSON]) ?? []
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertTrue(names.isSuperset(of: ["start_recording", "stop_recording", "get_status", "edit_recording", "export_recording", "list_recordings"]))
        for t in tools { XCTAssertEqual((t["inputSchema"] as? Automation.JSON)?["type"] as? String, "object") }
        let bad = await server.handle(["jsonrpc": "2.0", "id": 3, "method": "nope"])
        XCTAssertEqual((bad?["error"] as? Automation.JSON)?["code"] as? Int, -32601)
    }

    /// edit + analyze + list through the MCP tool path, on a real file, without the app.
    func testFileToolsThroughMCP() async throws {
        let dir = TestMedia.tempDir("mcp-files")
        let writer = try RecordingWriter(url: dir.appendingPathComponent("Talk.mov"), fileType: .mov,
                                         video: .init(width: 640, height: 360, fps: 30, codec: .hevc, bitrate: 1_000_000),
                                         audio: [.init(kind: .microphone, channels: 1, bitrate: 96_000)],
                                         queue: DispatchQueue(label: "mcp"), realTime: true)
        var began = false
        TestMedia.feed(writer: writer, start: 0, seconds: 8, system: false, micAmplitude: { t in t >= 3 && t < 5 ? 0 : 0.5 }) { _ in
            if !began { writer.begin(at: .zero); began = true }
        }
        let src = try TestMedia.finish(writer, at: 8)
        let server = MCPServer()
        func call(_ name: String, _ args: Automation.JSON) async -> Automation.JSON {
            let reply = await server.handle(["jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": ["name": name, "arguments": args]])
            let text = (((reply?["result"] as? Automation.JSON)?["content"] as? [Automation.JSON])?.first?["text"] as? String) ?? "{}"
            return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? Automation.JSON ?? [:]
        }
        let analysis = await call("analyze_silence", ["path": src.path])
        XCTAssertEqual(analysis["silence_count"] as? Int, 1, "\(analysis)")
        let edit = await call("edit_recording", ["path": src.path, "remove_silence": true, "cut": ["0:00-0:01"]])
        XCTAssertEqual(edit["ok"] as? Bool, true, "\(edit)")
        let edited = try XCTUnwrap(edit["edited_seconds"] as? Double)
        XCTAssertEqual(edited, 8 - 1 - 1.7, accuracy: 0.3)
        XCTAssertEqual(edit["reencoded"] as? Bool, false)
        let list = await call("list_recordings", ["folder": dir.path])
        XCTAssertEqual(list["count"] as? Int, 2)
        let export = await call("export_recording", ["path": src.path, "preset": "audioOnly"])
        XCTAssertEqual(export["ok"] as? Bool, true, "\(export)")
        let badPath = await call("edit_recording", ["path": "/nonexistent.mov", "speed": 2])
        XCTAssertEqual(badPath["ok"] as? Bool, false)
    }
}
