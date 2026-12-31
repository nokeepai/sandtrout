import Foundation
import XCTest
@testable import Sandtrout

/// Runs the box's `ht` for real, under /bin/sh in a fake home with a stand-in `curl`: what waits
/// where while the Mac is away, what is given up, and what an agent's tools say meanwhile.
final class BoxShimTests: XCTestCase {
    private var root: URL!
    private var home: URL { root.appendingPathComponent("home") }
    private var shm: URL { root.appendingPathComponent("shm") }
    private var bin: URL { root.appendingPathComponent("bin") }
    private var log: URL { root.appendingPathComponent("curl.log") }
    private var disk: URL { home.appendingPathComponent(".tako/hooks/S") }
    private var ram: URL { shm.appendingPathComponent("tako-hooks/S") }
    private var config: RemoteAgentConfig { RemoteAgentConfig(port: 47_830, home: home.path) }
    private let session = ["HT_SESSION_ID": "S", "HT_HOOK_TOKEN": "T0PSECRET"]

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("shim-\(UUID().uuidString)")
        for folder in [home, shm, bin] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        FlockStub.install(in: bin)
        for file in config.files() {
            try FileManager.default.createDirectory(atPath: (file.path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try file.contents.write(toFile: file.path, atomically: true, encoding: .utf8)
        }
        // `$ROOT/answer` holds the HTTP status, or "down <curl's exit>" without a tunnel. An event with
        // the text "heavy" is answered with `$ROOT/heavy`.
        let curl = bin.appendingPathComponent("curl")
        try #"""
        #!/bin/sh
        for a; do
          [ "$before" = --data-binary ] && from="$a"
          case "$a" in X-HT-Dropped:*) dropped="${a#X-HT-Dropped: }" ;; esac
          before="$a"; url="$a"
        done
        # Only asks whether anybody answers.
        if [ -z "$from" ]; then case "$(cat "$ROOT/answer")" in "down "*) exit 7 ;; esac; exit 0; fi
        if [ "$from" = @- ]; then body=$(cat); else body=$(cat "${from#@}"); fi
        answer=$(cat "$ROOT/answer")
        case "$body" in *heavy*) [ -f "$ROOT/heavy" ] && answer=$(cat "$ROOT/heavy") ;; esac
        case "$answer" in "down "*) case "$*" in *http_code*) printf 000 ;; esac; exit "${answer#down }" ;; esac
        case "$answer" in 2*) printf '%s %s dropped=%s\n' "${url##*/}" "$body" "$dropped" >> "$ROOT/curl.log" ;; esac
        case "$*" in *http_code*) printf '%s' "$answer" ;; esac
        """#.write(to: curl, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: curl.path)
        try answer("200")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func answer(_ text: String, heavy: String? = nil) throws {
        try text.write(to: root.appendingPathComponent("answer"), atomically: true, encoding: .utf8)
        try heavy?.write(to: root.appendingPathComponent("heavy"), atomically: true, encoding: .utf8)
    }

    @discardableResult
    private func ht(_ arguments: String..., stdin: String = "") throws -> String {
        let input = root.appendingPathComponent("stdin-\(UUID().uuidString)")
        try stdin.write(to: input, atomically: true, encoding: .utf8)
        let process = Process(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [config.htPath] + arguments
        process.environment = session.merging(["HOME": home.path, "PATH": bin.path + ":/usr/bin:/bin", "ROOT": root.path, "TAKO_SHM_DIR": shm.path]) { $1 }
        process.standardInput = try FileHandle(forReadingFrom: input)
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func event(_ name: String, _ more: String = "") -> String { "{\"hook_event_name\":\"\(name)\"\(more.isEmpty ? "" : "," + more)}" }

    private func waiting(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.first?.isNumber == true }.sorted()
    }

    private func sent() -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// Hooks go out in the background; a flush waits for the one that is at it.
    private func flushed() throws -> [String] {
        for _ in 0..<100 {
            try ht("flush")
            if try waiting(disk).isEmpty { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return sent()
    }

    private func object(_ line: some StringProtocol) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], String(line))
    }

    // MARK: - The queue

    /// The box starts again while the Mac is away: its RAM is gone, the end of the turn isn't.
    func testWhatWaitsOutlivesARestartOfTheBox() throws {
        try answer("down 7")
        try ht("hook", "claude", stdin: event("UserPromptSubmit", #""prompt":"p""#))
        try ht("hook", "claude", stdin: event("Stop"))
        XCTAssertEqual(try waiting(disk), ["000000001.claude", "000000002.claude"])
        let hooks = disk.deletingLastPathComponent()
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: hooks.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: disk.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.appendingPathComponent("auth").path), "the token is never on disk")

        try FileManager.default.removeItem(at: shm)
        try FileManager.default.createDirectory(at: shm, withIntermediateDirectories: true)
        // A power cut can leave the counter empty; the files still say which number is next.
        try Data().write(to: disk.appendingPathComponent("last"))
        try answer("200")
        try ht("hook", "claude", stdin: event("SessionStart"))
        XCTAssertEqual(try flushed(), [#"claude {"hook_event_name":"UserPromptSubmit","prompt":"p"} dropped=0"#,
                                      #"claude {"hook_event_name":"Stop"} dropped=0"#, #"claude {"hook_event_name":"SessionStart"} dropped=0"#])
    }

    func testWhatAnOlderShimLeftInRAMGoesFirst() throws {
        try answer("down 7")
        try FileManager.default.createDirectory(at: ram, withIntermediateDirectories: true)
        for (name, body) in [("000000011.claude", event("UserPromptSubmit")), ("000000012.codex", event("PreToolUse")), ("last", "12\n")] {
            try body.write(to: ram.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try ht("hook", "claude", stdin: event("Stop"))
        try answer("200")
        XCTAssertEqual(try flushed(), [#"claude {"hook_event_name":"UserPromptSubmit"} dropped=0"#, #"codex {"hook_event_name":"PreToolUse"} dropped=0"#,
                                      #"claude {"hook_event_name":"Stop"} dropped=0"#])
        XCTAssertEqual(try waiting(ram), [])
    }

    func testOnlyWhatToolsDidIsDroppedAndCounted() throws {
        try answer("down 7")
        try ht("hook", "claude", stdin: event("Stop"))
        // Quoted in a prompt, a tool's event is still a prompt.
        let prompt = event("UserPromptSubmit", #""prompt":"{\"hook_event_name\":\"PreToolUse\"}""#)
        for number in 2...202 {
            let body = number == 2 ? prompt : number == 3 ? event("Notification") : event(number % 2 == 0 ? "PreToolUse" : "PostToolUse")
            try body.write(to: disk.appendingPathComponent(String(format: "%09d.claude", number)), atomically: true, encoding: .utf8)
        }
        try ht("hook", "claude", stdin: event("StopFailure"))
        let kept = try waiting(disk)
        XCTAssertEqual(kept.count, 200)
        XCTAssertEqual(kept.prefix(4), ["000000001.claude", "000000002.claude", "000000003.claude", "000000007.claude"])
        XCTAssertEqual(kept.last, "000000203.claude")

        try answer("200")
        let sent = try flushed()
        XCTAssertEqual(sent.count, 200)
        XCTAssertEqual(sent.first, #"claude {"hook_event_name":"Stop"} dropped=3"#)
        XCTAssertEqual(sent.filter { !$0.hasSuffix("dropped=0") }.count, 1, "said once")
    }

    func testAnEventThatNeverArrivesWholeLetsTheOthersThroughAfterThreeTries() throws {
        try answer("down 7")
        try ht("hook", "claude", stdin: event("PreToolUse", #""tool_name":"heavy""#))
        try ht("hook", "claude", stdin: event("Stop"))
        // Without a link nothing is ever given up, however often it is tried.
        for _ in 0..<5 { try ht("flush") }
        XCTAssertEqual(try waiting(disk).count, 2)
        try answer("200", heavy: "408")
        for _ in 0..<2 { try ht("flush") }
        XCTAssertEqual(try waiting(disk).count, 2)
        XCTAssertEqual(try flushed(), [#"claude {"hook_event_name":"Stop"} dropped=1"#])

        // Not so the end of a turn: it is tried until it arrives.
        try ht("hook", "claude", stdin: event("Stop", #""last_assistant_message":"heavy""#))
        for _ in 0..<5 { try ht("flush") }
        XCTAssertEqual(try waiting(disk).count, 1)
    }

    /// A full disk takes half an event, or an empty file: the end of a turn was lost that way.
    func testAFullDiskLeavesTheEventInMemory() throws {
        let copy = bin.appendingPathComponent("cp")
        try "#!/bin/sh\nfor to; do :; done\nprintf '{' > \"$to\"\nexit 1\n".write(to: copy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: copy.path)
        try answer("down 7")
        try ht("hook", "claude", stdin: event("Stop"))
        XCTAssertEqual(try waiting(ram), ["000000001.claude"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: disk.path), [], "nothing half written")
        XCTAssertEqual(try String(contentsOf: ram.appendingPathComponent("000000001.claude"), encoding: .utf8), event("Stop"))
    }

    /// The disk filled up while the link was down: the older prompt came after the end of its turn.
    func testEventsKeepTheirOrderWhenTheDiskFillsUpMeanwhile() throws {
        try answer("down 7")
        try ht("hook", "claude", stdin: event("UserPromptSubmit"))
        let copy = bin.appendingPathComponent("cp")
        try "#!/bin/sh\nexit 1\n".write(to: copy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: copy.path)
        try ht("hook", "claude", stdin: event("Stop"))
        XCTAssertEqual(try waiting(ram), ["000000002.claude"])
        try FileManager.default.removeItem(at: copy)
        try ht("hook", "claude", stdin: event("SessionEnd"))
        try answer("200")
        XCTAssertEqual(try flushed().map { $0.components(separatedBy: "\"")[3] }, ["UserPromptSubmit", "Stop", "SessionEnd"])
    }

    func testALongOutputIsSentWithoutItsBeginning() throws {
        let long = String(repeating: "building ", count: 20_000)
        try ht("hook", "claude", stdin: event("PostToolUse", #""tool_name":"Bash","tool_input":{"command":"make test"},"tool_response":{"stdout":"\#(long) 48 passed","stderr":"","backgroundTaskId":"b1"}"#))
        try ht("hook", "codex", stdin: event("PostToolUse", #""tool_name":"Bash","tool_response":"\#(long) 3 failed""#))
        try ht("hook", "claude", stdin: event("PostToolUse", #""tool_name":"Read","tool_use_id":"t1","tool_response":{"file":"\#(long)"}"#))
        try ht("hook", "claude", stdin: event("Stop", #""last_assistant_message":"\#(long)""#))
        let events = try flushed().map { try object($0.dropFirst($0.prefix { $0 != "{" }.count).dropLast(" dropped=0".count)) }
        XCTAssertEqual(events.count, 4)
        let response = try XCTUnwrap(events[0]["tool_response"] as? [String: Any])
        let output = try XCTUnwrap(response["stdout"] as? String)
        XCTAssertTrue(output.hasSuffix("48 passed") && output.count == 16_000)
        XCTAssertEqual(response["backgroundTaskId"] as? String, "b1")
        XCTAssertEqual((events[0]["tool_input"] as? [String: String])?["command"], "make test")
        XCTAssertEqual((events[1]["tool_response"] as? String)?.hasSuffix("3 failed"), true)
        XCTAssertNil(events[2]["tool_response"])
        XCTAssertEqual(events[2]["tool_use_id"] as? String, "t1")
        XCTAssertEqual(events[3]["last_assistant_message"] as? String, long, "only a tool's output is cut")
    }

    // MARK: - Tools without the link

    func testAnAgentThatStartsWithoutTheLinkStillGetsItsTools() throws {
        try answer("down 7")
        let asked = [#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#,
                     #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, #"{"jsonrpc":"2.0","id":"b","method":"tools/list"}"#,
                     #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_terminals"}}"#, #"{"jsonrpc":"2.0","id":4,"method":"ping"}"#]
            .joined(separator: "\n") + "\n"
        let answers = try ht("mcp", stdin: asked).split(separator: "\n").map { try object($0) }
        guard answers.count == 4 else { return XCTFail("one for each request, none for the notification: \(answers)") }
        let hello = try XCTUnwrap(answers[0]["result"] as? [String: Any])
        XCTAssertEqual(answers[0]["id"] as? Int, 1)
        XCTAssertEqual(hello["protocolVersion"] as? String, "2025-03-26")
        XCTAssertNotNil((hello["capabilities"] as? [String: Any])?["tools"])
        let tools = try XCTUnwrap((answers[1]["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(answers[1]["id"] as? String, "b")
        XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }).subtracting([AskChrome.name]), BridgeScope.tools)
        XCTAssertTrue(tools.allSatisfy { $0["inputSchema"] is [String: Any] })
        let refused = try XCTUnwrap(answers[2]["error"] as? [String: Any])
        XCTAssertEqual(refused["message"] as? String, "The link to the Mac is down, so nothing was done. Try again in a minute.")
        XCTAssertNotNil(answers[3]["result"], "an error here would make a CLI give the server up")

        let browser = try ht("mcp", "browser", stdin: asked).split(separator: "\n").map { try object($0) }
        let offered = (browser.dropFirst().first?["result"] as? [String: Any])?["tools"] as? [[String: Any]]
        XCTAssertEqual(offered?.compactMap { $0["name"] as? String }, CloudBrowserTools.list.compactMap { $0["name"] as? String })

        // It broke while a call was on its way: that may have been done.
        try answer("down 52")
        let cut = try object(try ht("mcp", stdin: #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"send_message"}}"# + "\n"))
        XCTAssertEqual(((cut["error"] as? [String: Any])?["message"] as? String)?.contains("Check whether this was done"), true)
    }

    func testTheOfflineAnswersAreTheSameEachTime() {
        XCTAssertEqual(OfflineTools.contents(offersBrowser: true), OfflineTools.contents(offersBrowser: true), "the box's files are told apart by contents")
        XCTAssertFalse(OfflineTools.contents(offersBrowser: false).contains("\"browser\":{"))
    }
}
