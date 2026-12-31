import XCTest
@testable import Sandtrout

/// Old team boards on their way to the server. All boards and projects here are made up.
@MainActor
final class BoardImportTests: XCTestCase {
    private final class Server {
        var place: BoardImport.Place? = .init(epoch: "e1", connection: 1, projects: 1)
        var folders: [String: String] = [:]
        var known: Int? = 0
        var takes = true
        var sent: [(folder: String, source: String, notes: [BrainJSON])] = []
        var looks = 0
        var told: [UserFacingError] = []
        var whileSending: () -> Void = {}
    }

    private let suite = "tako-board-import-tests"
    private var defaults: UserDefaults!
    private var home = ""
    private var server = Server()

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        home = NSTemporaryDirectory() + "boards-" + UUID().uuidString
        server = Server()
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(atPath: home)
    }

    private func project(_ name: String, _ board: String?) throws -> String {
        let root = home + "/" + name
        try FileManager.default.createDirectory(atPath: root + "/.git", withIntermediateDirectories: true)
        if let board { try Data(board.utf8).write(to: URL(fileURLWithPath: root + "/.git/tako-board.json")) }
        server.folders[root] = "/srv/" + name
        return root
    }

    private func note(_ text: String, author: String = "api") -> String { #"{"author":"\#(author)","text":"\#(text)","date":"2026-05-01T10:00:00Z"}"# }

    private func boards(_ roots: [String]) -> BoardImport {
        let server = server
        return BoardImport(.init(
            place: { server.place }, folders: { roots }, roots: { $0 },
            find: { server.looks += 1; return server.folders[$0] }, count: { _ in server.known },
            send: { folder, source, notes in
                server.sent.append((folder, source, notes))
                server.whileSending()
                return server.takes
            },
            tell: { server.told.append($0) }), defaults: defaults)
    }

    private func run(_ boards: BoardImport) async {
        boards.serviceChanged()
        while let task = boards.running { await task.value }
    }

    func testABoardGoesOverOnceAndItsFileStaysAsItWas() async throws {
        let text = "[" + note("Use /v2") + "," + note("Port 4100", author: "web") + "]"
        let root = try project("atlas", text), boards = boards([root])
        await run(boards)
        XCTAssertEqual(server.sent.map(\.folder), ["/srv/atlas"])
        XCTAssertEqual(server.sent.first?.notes.first, .object(["author": .string("api"), "text": .string("Use /v2"), "date": .string("2026-05-01T10:00:00Z")]))
        XCTAssertEqual(server.sent.first?.notes.count, 2)
        XCTAssertEqual(try String(contentsOfFile: root + "/.git/tako-board.json", encoding: .utf8), text)
        server.place = .init(epoch: "e1", connection: 2, projects: 1)
        await run(boards)
        await run(self.boards([root]))
        XCTAssertEqual(server.sent.count, 1, "neither the next connection nor the next start of Sandtrout sends it again")
        XCTAssertTrue(server.told.isEmpty)
    }

    func testAnotherMemoryOfTheServiceGetsItAgainUnderTheSameName() async throws {
        let root = try project("atlas", "[" + note("Use /v2") + "]")
        await run(boards([root]))
        server.place = .init(epoch: "e2", connection: 1, projects: 1)
        await run(boards([root]))
        XCTAssertEqual(server.sent.count, 2)
        XCTAssertEqual(Set(server.sent.map(\.source)).count, 1)
        let source = try XCTUnwrap(server.sent.first?.source)
        XCTAssertTrue(source.hasPrefix("mac:atlas:"))
        XCTAssertFalse(source.contains(home))
        XCTAssertNotEqual(boards([]).source("/a/atlas"), boards([]).source("/b/atlas"))
    }

    func testWhatTheServiceDidntTakeIsSentAgainLater() async throws {
        let root = try project("atlas", "[" + note("Use /v2") + "]"), boards = boards([root])
        server.takes = false
        await run(boards)
        await run(boards)
        XCTAssertEqual(server.sent.count, 1, "not again on the same connection")
        (server.takes, server.place) = (true, .init(epoch: "e1", connection: 2, projects: 1))
        await run(boards)
        XCTAssertEqual(server.sent.count, 2)
        server.place = .init(epoch: "e1", connection: 3, projects: 1)
        await run(boards)
        XCTAssertEqual(server.sent.count, 2)
    }

    func testNothingHappensWithoutAConnectionABoardOrAFolderThere() async throws {
        let with = try project("atlas", "[" + note("Use /v2") + "]"), without = try project("web", nil), empty = try project("docs", "[]")
        server.place = nil
        await run(boards([with]))
        XCTAssertEqual(server.looks, 0)
        server.place = .init(epoch: "e1", connection: 1, projects: 1)
        await run(boards([without, empty]))
        XCTAssertEqual(server.looks, 0, "the server is only asked about projects that have a board")
        server.folders = [:]
        let boards = boards([with])
        await run(boards)
        XCTAssertTrue(server.sent.isEmpty)
        (server.folders, server.place) = ([with: "/srv/atlas"], .init(epoch: "e1", connection: 1, projects: 2))
        await run(boards)
        XCTAssertEqual(server.sent.count, 1, "once the project is there")
        XCTAssertTrue(server.told.isEmpty)
    }

    func testAnUnreachableBoardIsLeftForLater() async throws {
        let root = try project("atlas", "[" + note("Use /v2") + "]")
        server.known = nil
        await run(boards([root]))
        XCTAssertTrue(server.sent.isEmpty)
        server.known = 0
        await run(boards([root]))
        XCTAssertEqual(server.sent.count, 1)
    }

    func testABrokenOrHugeFileIsSaidOnceAndHoldsUpNobody() async throws {
        let broken = try project("a", "{not a board"), huge = try project("b", "[" + String(repeating: " ", count: OldBoard.mostBytes) + "]")
        let folder = try project("c", nil), good = try project("d", "[" + note("Use /v2") + "]")
        try FileManager.default.createDirectory(atPath: folder + "/.git/tako-board.json", withIntermediateDirectories: true)
        await run(boards([broken, huge, folder, good]))
        XCTAssertEqual(server.sent.map(\.folder), ["/srv/d"])
        XCTAssertEqual(server.told.count, 3)
        XCTAssertFalse(server.told.contains { ($0.headline + $0.detail).contains(home) })
        await run(boards([broken, huge, folder, good]))
        XCTAssertEqual(server.told.count, 3)
    }

    func testANoteThatIsDamagedDoesntHideTheOthers() async throws {
        await run(boards([try project("atlas", "[" + note("One") + #",{"author":5},"# + note("Two") + "]")]))
        XCTAssertEqual(server.sent.first?.notes.compactMap { $0["text"]?.text }, ["One", "Two"])
    }

    func testANoteWithAKeyStaysHere() async throws {
        let key = "ghp_0123456789abcdefghij0123"
        await run(boards([try project("atlas", "[" + note("Use " + key) + "," + note("Use /v2") + "]")]))
        XCTAssertEqual(server.sent.first?.notes.compactMap { $0["text"]?.text }, ["Use /v2"])
        XCTAssertEqual(server.told.count, 1)
        XCTAssertFalse(server.told.contains { ($0.headline + $0.detail).contains(key) })
        XCTAssertTrue(server.told.first?.detail.hasPrefix("One note stays") == true)
    }

    func testABoardWithNothingButKeysIsNotCalledBrought() async throws {
        await run(boards([try project("atlas", "[" + note("Use ghp_0123456789abcdefghij0123") + "]")]))
        XCTAssertTrue(server.sent.isEmpty)
        XCTAssertEqual(server.told.map(\.headline), ["The old team board of atlas wasn't brought to your server."])
    }

    func testARepairedFileMayStillHaveSomethingToSay() async throws {
        let root = try project("atlas", "{not a board")
        await run(boards([root]))
        _ = try project("atlas", "[" + note("Use ghp_0123456789abcdefghij0123") + "," + note("Use /v2") + "]")
        await run(boards([root]))
        XCTAssertEqual(server.told.count, 2)
    }

    func testTheFolderFromNaibsMoveCountsOnlyWhileItIsThere() async throws {
        let place = BrainFolder.project(name: "atlas", url: "https://github.com/acme/atlas.git", inside: "")
        func look(_ code: Int) async throws -> (String?, [[String: String]]) {
            var asked: [[String: String]] = []
            let found = try await BrainFolder.look(chosen: "/srv/old", else: place) { names in
                asked.append(names)
                let isFirst = names["TAKO_FOLDER"] != nil
                return BoxCommandResult(exitCode: isFirst ? code : 0, stdout: isFirst ? (code == 0 ? "/srv/real\n" : "") : "/home/x/work/atlas\n", stderr: "", timedOut: false)
            }
            return (found, asked)
        }
        let there = try await look(0), gone = try await look(BrainFolder.noFolderCode), noAnswer = try await look(255)
        XCTAssertEqual(there.0, "/srv/real")
        XCTAssertEqual(there.1.count, 1)
        XCTAssertEqual(gone.0, "/home/x/work/atlas")
        XCTAssertEqual(gone.1.last?[BrainFolder.onlyLook], "1", "it only looks")
        XCTAssertNil(noAnswer.0, "nobody said that it is gone")
        XCTAssertEqual(noAnswer.1.count, 1)
    }

    func testNotesWrittenThereSinceAreNotPushedOut() async throws {
        let root = try project("atlas", "[" + (1...10).map { note("Old \($0)") }.joined(separator: ",") + "]")
        server.known = TeamBoard.noteCap
        await run(boards([root]))
        XCTAssertTrue(server.sent.isEmpty)
        await run(boards([root]))
        XCTAssertEqual(server.told.map(\.detail), ["10 notes stay on this Mac only, because the board there is full."], "said once")
        server.known = TeamBoard.noteCap - 3
        await run(boards([root]))
        XCTAssertEqual(server.sent.first?.notes.compactMap { $0["text"]?.text }, ["Old 8", "Old 9", "Old 10"])
        XCTAssertEqual(server.told.last?.detail, "7 notes stay on this Mac only, because the board there had no more room.")
    }

    func testAFullBoardFitsIntoOneLine() throws {
        let long = String(repeating: "/👩‍👩‍👧‍👦", count: 700)
        guard case .notes(let board) = OldBoard.read(try project("atlas", "[" + (0..<200).map { note("\($0)" + long) }.joined(separator: ",") + "]")) else { return XCTFail("it wasn't read") }
        let notes = board.fitting(200)
        XCTAssertLessThan(try JSONEncoder().encode(notes).count, 700_000)
        XCTAssertTrue(notes.last?["text"]?.text?.hasPrefix("199") == true, "the newest come along")
        XCTAssertTrue(notes.allSatisfy { ($0["text"]?.text?.unicodeScalars.count ?? 0) <= OldBoard.longestNote })
        XCTAssertTrue(notes.last?["text"]?.text?.hasSuffix("…") == true)
    }

    func testAnotherMemoryInTheMiddleEndsTheRoundAndStartsANewOne() async throws {
        let roots = [try project("a", "[" + note("One") + "]"), try project("b", "[" + note("Two") + "]")]
        let server = server
        server.whileSending = {
            server.whileSending = {}
            server.place = .init(epoch: "e2", connection: 2, projects: 1)
        }
        await run(boards(roots))
        XCTAssertEqual(server.sent.map(\.folder), ["/srv/a", "/srv/a", "/srv/b"])
    }

    /// The script that starts agents copies a project that isn't there. Looking never does.
    func testLookingCopiesNothingToTheServer() throws {
        try FileManager.default.createDirectory(atPath: home + "/work", withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", BrainFolder.script]
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": home, "TAKO_NAME": "atlas", "TAKO_URL": "file://\(home)/nowhere.git", "TAKO_INSIDE": "", BrainFolder.onlyLook: "1"]
        (process.standardOutput, process.standardError) = (Pipe(), Pipe())
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(Int(process.terminationStatus), BrainFolder.noFolderCode)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home + "/work"), [])
    }
}
