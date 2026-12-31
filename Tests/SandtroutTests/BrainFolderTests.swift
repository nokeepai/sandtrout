import XCTest
@testable import Sandtrout

/// Where an agent works on the server, how its terminal is reached, and what a start asks for.
final class BrainFolderTests: XCTestCase {
    private var home = ""

    override func setUpWithError() throws {
        home = NSTemporaryDirectory() + "brain-folder-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home + "/work", withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: home) }

    private func sh(_ script: String, _ env: [String: String] = [:]) throws -> BoxCommandResult {
        let process = Process(), out = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.currentDirectoryURL = URL(fileURLWithPath: home)
        process.environment = ["PATH": "/usr/bin:/bin:/usr/local/bin", "HOME": home, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null"]
            .merging(env) { $1 }
        (process.standardOutput, process.standardError) = (out, errors)
        try process.run()
        let said = out.fileHandleForReading.readDataToEndOfFile(), wrong = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return BoxCommandResult(exitCode: Int(process.terminationStatus), stdout: String(decoding: said, as: UTF8.self),
                                stderr: String(decoding: wrong, as: UTF8.self), timedOut: false)
    }

    private func find(_ folder: BrainFolder, name: String = "atlas") throws -> Result<String, BrainStartRefusal> {
        BrainFolder.read(try sh(BrainFolder.script, XCTUnwrap(folder.names)), name: name)
    }

    private func project(_ url: String, inside: String = "") -> BrainFolder { .project(name: "atlas", url: url, inside: inside) }

    func testTheProjectThereIsUsedWhateverItsAddressLooksLike() throws {
        XCTAssertEqual(try sh("cd work && git init -q atlas && cd atlas && mkdir app && git remote add origin git@github.com:Acme/atlas.git").exitCode, 0)
        let real = try sh("cd work/atlas && pwd -P").stdout.trimmingCharacters(in: .newlines)
        XCTAssertEqual(try find(project("https://github.com/acme/atlas.git")), .success(real))
        XCTAssertEqual(try find(project("https://github.com/acme/atlas", inside: "app")), .success(real + "/app"))
        XCTAssertEqual(try find(project("https://github.com/acme/atlas", inside: "gone")), .success(real), "a folder that isn't there yet")
    }

    func testAnotherProjectWithTheSameNameIsNeverUsed() throws {
        XCTAssertEqual(try sh("cd work && git init -q atlas && git -C atlas remote add origin https://github.com/other/atlas.git").exitCode, 0)
        guard case .failure(let refusal) = try find(project("https://github.com/acme/atlas.git")) else { return XCTFail("it was used") }
        XCTAssertTrue(refusal.why.contains("another project"), refusal.why)
    }

    func testACopyThatFailsLeavesNothingBehind() throws {
        guard case .failure(let refusal) = try find(project("file://\(home)/nowhere/atlas.git")) else { return XCTFail("nothing was there") }
        XCTAssertTrue(refusal.why.contains("couldn't be copied"), refusal.why)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home + "/work"), [])
    }

    func testAFolderOnTheServer() throws {
        let real = try sh("pwd -P", [:]).exitCode
        XCTAssertEqual(real, 0)
        guard case .success(let path) = try find(.home) else { return XCTFail("the home folder is there") }
        XCTAssertTrue(path.hasSuffix((home as NSString).lastPathComponent), path)
        XCTAssertEqual(try find(.server(home + "/gone"), name: "gone"), .failure(.init("gone isn't a folder on your server.")))
    }

    func testAWorktreeOnThisMacMeansTheProjectThere() {
        let url = "https://github.com/acme/atlas.git"
        XCTAssertEqual(BrainFolder.project(url: url, inside: ".claude/worktrees/x"), project(url))
        XCTAssertEqual(BrainFolder.project(url: url, inside: "app"), project(url, inside: "app"))
        XCTAssertNil(BrainFolder.onlyHere.names)
    }

    func testTheTerminalComesBackAndSaysWhyOnlyOnce() throws {
        // Three lost connections, then the end of the agent, then this test ends the loop.
        let ssh = "n=$(cat n 2>/dev/null || echo 0); n=$((n + 1)); echo $n > n; [ $n -lt 6 ] || exit 0; (exit $([ $n -lt 4 ] && echo 255 || echo 1))"
        let result = try sh("cd \"$HOME\"; sleep() { :; }; " + BrainPane.loop(ssh))
        // The mouse, which the lost connection left on, is off before anything is said.
        let reset = "\u{1B}[?1000l\u{1B}[?1002l\u{1B}[?1003l\u{1B}[?1005l\u{1B}[?1006l\u{1B}[?1015l\u{1B}[?1004l\u{1B}[?2004l\u{1B}[?25h"
        XCTAssertTrue(result.stdout.hasPrefix(reset + "[sandtrout]"), result.stdout.debugDescription)
        XCTAssertEqual(result.stdout.replacingOccurrences(of: reset, with: ""), """
            [sandtrout] No connection to your server. Trying again.
            [sandtrout] This maker has no terminal open on the server now.

            """)
    }

    func testAStartAsksForWhatTheOwnerChose() {
        var start = BrainStart(kind: "codex", label: "api", cwd: "/home/user/work/atlas", task: "Fix it")
        start.arguments = ["--search"]
        start.worktree = true
        XCTAssertEqual(start.fields["kind"], .string("codex"))
        XCTAssertEqual(start.fields["task"], .string("Fix it"))
        XCTAssertEqual(start.fields["worktree"], .bool(true))
        XCTAssertNil(start.fields["mode"], "the maker's own")
    }
}
