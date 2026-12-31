import XCTest
@testable import Sandtrout

/// `ht heavy` while it is queued: an agent whose shell stops it must see that nothing ran.
final class HeavyWaitTests: XCTestCase {
    func testAQueuedJobSaysItHasNotStartedAndSaysSoWhenStopped() throws {
        let ht = try XCTUnwrap(Bundle.main.resourceURL?.appendingPathComponent("bin/ht").path)
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ht))
        // Short: a socket's path has room for 103 bytes.
        let id = UUID().uuidString.prefix(8)
        let socket = "/tmp/tako-heavy-\(id).sock", ran = NSTemporaryDirectory() + "heavy-ran-\(id)"
        var asked: ControlRequest?
        var held: [ControlServer.Reply] = []
        let server = ControlServer(path: socket, identify: { _ in .unknown }) { request, _, _, reply in
            if request.text == "place" { reply(.success(text: "2 ahead of you; running now: @api npm test (4 min)")); return }
            asked = request
            held.append(reply)
        }
        try server.start()
        defer { server.stop(); held.forEach { $0(.success()) } }

        let job = Process(), errors = Pipe()
        job.executableURL = URL(fileURLWithPath: ht)
        job.arguments = ["heavy", "--", "/usr/bin/touch", ran]
        job.environment = ProcessInfo.processInfo.environment.merging(["HT_SOCKET": socket]) { _, new in new }
        job.standardError = errors
        let lock = NSLock()
        var output = ""
        let spoke = expectation(description: "says where it stands")
        errors.fileHandleForReading.readabilityHandler = { handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            lock.lock()
            let first = output.isEmpty && !text.isEmpty
            output += text
            lock.unlock()
            if first { spoke.fulfill() }
        }
        let ended = expectation(description: "stopped")
        job.terminationHandler = { _ in ended.fulfill() }
        try job.run()
        wait(for: [spoke], timeout: 20)
        XCTAssertEqual(asked?.command, "touch", "the path isn't shown to others")
        job.terminate()
        wait(for: [ended], timeout: 10)
        Thread.sleep(forTimeInterval: 0.3)
        errors.fileHandleForReading.readabilityHandler = nil
        lock.lock()
        defer { lock.unlock() }
        XCTAssertTrue(output.contains("not started yet"), output)
        XCTAssertTrue(output.contains("2 ahead of you; running now: @api npm test"), output)
        XCTAssertTrue(output.contains("The command never started"), output)
        XCTAssertEqual(job.terminationStatus, 128 + SIGTERM)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran))
    }

    /// The same hold response applies to critical memory and disk pressure.
    func testAnOverdueJobWaitsOnWhileMemoryIsCritical() throws {
        let ht = try XCTUnwrap(Bundle.main.resourceURL?.appendingPathComponent("bin/ht").path)
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ht))
        let id = UUID().uuidString.prefix(8)
        let socket = "/tmp/tako-heavy-\(id).sock", ran = NSTemporaryDirectory() + "heavy-ran-\(id)"
        defer { try? FileManager.default.removeItem(atPath: ran) }
        var acquires = 0, ranWhileHeld = false
        var overdue: [String] = []
        var held: [ControlServer.Reply] = []
        let server = ControlServer(path: socket, identify: { _ in .unknown }) { request, _, _, reply in
            switch request.text {
            case "acquire":
                acquires += 1
                held.append(reply)
            case "overdue":
                ranWhileHeld = ranWhileHeld || FileManager.default.fileExists(atPath: ran)
                overdue.append(overdue.count < 2 ? "hold" : "go")
                reply(.success(text: overdue.last))
            default:
                reply(.success(text: "you're next"))
            }
        }
        try server.start()
        defer { server.stop(); held.forEach { $0(.success()) } }

        let job = Process()
        job.executableURL = URL(fileURLWithPath: ht)
        job.arguments = ["heavy", "--", "/usr/bin/touch", ran]
        job.environment = ProcessInfo.processInfo.environment.merging(["HT_SOCKET": socket, "HT_HEAVY_WAIT": "1"]) { _, new in new }
        let errors = Pipe()
        job.standardError = errors
        let ended = expectation(description: "ran in the end")
        job.terminationHandler = { _ in ended.fulfill() }
        try job.run()
        wait(for: [ended], timeout: 30)
        guard !job.isRunning else {
            job.terminate()
            return XCTFail("The queued process failed to finish")
        }
        XCTAssertEqual(overdue, ["hold", "hold", "go"])
        XCTAssertEqual(acquires, 3, "it asks again each time, which keeps its place")
        XCTAssertFalse(ranWhileHeld)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ran))
        let output = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertTrue(output.contains("running anyway"))
        XCTAssertFalse(output.contains("got a slot"))
    }
}
