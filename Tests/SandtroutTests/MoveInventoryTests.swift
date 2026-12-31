import XCTest
@testable import Sandtrout

/// What the move compares before and after. Every folder is made up, in a temporary home.
final class MoveInventoryTests: XCTestCase {
    private var home: URL!
    private let fm = FileManager.default
    private var old: URL { home.appendingPathComponent(".old") }
    private var new: URL { home.appendingPathComponent(".new") }

    override func setUpWithError() throws {
        let place = fm.temporaryDirectory.appendingPathComponent("inventory-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: place, withIntermediateDirectories: true)
        // As Claude Code sees it: the temporary folder is itself behind a link on a Mac.
        home = URL(fileURLWithPath: try XCTUnwrap(realpath(place.path, nil).map { String(cString: $0) }), isDirectory: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: home) }

    // MARK: - A made-up folder

    private func write(_ text: String, to path: String) throws {
        let file = home.appendingPathComponent(path)
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func save(_ entries: [[String: Any]], as name: String) throws {
        try write(String(decoding: try JSONSerialization.data(withJSONObject: entries), as: UTF8.self), to: ".old/\(name)")
    }

    private func claudeFolder(_ url: URL) -> String { AgentTranscript.projectFolder(url.path) }

    /// Two makers (one in a worktree), a shell, the leader and one ring.
    private func fill() throws {
        let worktree = old.appendingPathComponent("worktrees/shop/alpha")
        try fm.createDirectory(at: worktree, withIntermediateDirectories: true)
        try save([
            ["id": "A", "label": "alpha", "kind": "claude", "cwd": worktree.path, "agentSessionId": "talk-a"],
            ["id": "B", "label": "bravo", "kind": "codex", "cwd": "~"],
            ["id": "C", "label": "shell", "kind": "shell", "cwd": "~"],
            ["id": "S", "label": "naib", "kind": "claude", "cwd": old.appendingPathComponent("organizer").path,
             "agentSessionId": "talk-s", "organizer": true],
        ], as: "sessions.json")
        try save([["id": "D", "label": "delta", "kind": "claude", "cwd": "~"]], as: "closed.json")
        try save([["id": "R", "name": "checkout", "members": ["A", "B"]]], as: "groups.json")
        try write("notes", to: ".old/organizer-notes.md")
        try write("{}", to: ".old/organizer/plan.json")
        try write("{}", to: ".old/accounts/claude/work/settings.json")
        try write("talk", to: ".claude/projects/\(claudeFolder(worktree))/talk-a.jsonl")
        try write("talk", to: ".claude/projects/\(claudeFolder(old.appendingPathComponent("organizer")))/talk-s.jsonl")
    }

    /// As the move does it: the folder gets the new name and the old one leads to it.
    private func move(conversations: Bool = true) throws {
        try fm.moveItem(at: old, to: new)
        try fm.createSymbolicLink(atPath: old.path, withDestinationPath: new.path)
        guard conversations else { return }
        let projects = home.appendingPathComponent(".claude/projects")
        for name in try fm.contentsOfDirectory(atPath: projects.path) {
            let moved = name.replacingOccurrences(of: claudeFolder(old), with: claudeFolder(new))
            try fm.moveItem(at: projects.appendingPathComponent(name), to: projects.appendingPathComponent(moved))
        }
    }

    // MARK: - Tests

    func testAllIsThereAfterAMove() throws {
        try fill()
        let before = try MoveInventory.read(old)
        XCTAssertEqual(before.conversations.keys.sorted(), ["A cwd", "S cwd"])
        XCTAssertEqual(before.worktrees, ["shop/alpha"])
        XCTAssertEqual(before.accounts, ["claude/work"])
        try move()
        XCTAssertEqual(try MoveInventory.read(new), before)
        XCTAssertEqual(try MoveInventory.read(old), before, "the old name leads to the same data")
        XCTAssertNil(before.missing(in: try MoveInventory.read(new)))
    }

    func testComesBackFromDiskAsItWas() throws {
        try fill()
        let before = try MoveInventory.read(old)
        XCTAssertEqual(try JSONDecoder().decode(MoveInventory.self, from: JSONEncoder().encode(before)), before)
    }

    func testAForgottenConversationIsMissing() throws {
        try fill()
        let before = try MoveInventory.read(old)
        try move(conversations: false)
        XCTAssertEqual(before.missing(in: try MoveInventory.read(new)), "Missing after the move: 2 conversations (@alpha, @naib).")
    }

    func testAnotherConversationUnderTheNameIsMissing() throws {
        try fill()
        let before = try MoveInventory.read(old)
        try move()
        let file = ".claude/projects/\(claudeFolder(new.appendingPathComponent("worktrees/shop/alpha")))/talk-a.jsonl"
        try fm.removeItem(at: home.appendingPathComponent(file))
        try write("something else", to: file)
        XCTAssertEqual(before.missing(in: try MoveInventory.read(new)), "Missing after the move: 1 conversation (@alpha).")
    }

    func testAConversationThatWasNeverThereIsNotMissing() throws {
        try fill()
        try fm.removeItem(at: home.appendingPathComponent(".claude"))
        let before = try MoveInventory.read(old)
        XCTAssertTrue(before.conversations.isEmpty)
        try move(conversations: false)
        XCTAssertNil(before.missing(in: try MoveInventory.read(new)))
    }

    func testAnAccountsConversationsAreFound() throws {
        let folder = home.appendingPathComponent("code/.claude/worktrees/echo")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try save([["id": "E", "label": "echo", "kind": "claude", "cwd": "~/code", "worktreeName": "echo",
                   "account": "work", "agentSessionId": "talk-e"]], as: "sessions.json")
        try write("talk", to: ".old/accounts/claude/work/projects/\(claudeFolder(folder))/talk-e.jsonl")
        XCTAssertEqual(try MoveInventory.read(old).conversations.keys.sorted(), ["E worktree"])
    }

    func testSaysWhatIsGone() throws {
        try fill()
        let before = try MoveInventory.read(old)
        try fm.removeItem(at: old.appendingPathComponent("worktrees/shop/alpha"))
        try fm.removeItem(at: old.appendingPathComponent("groups.json"))
        try fm.removeItem(at: old.appendingPathComponent("organizer/plan.json"))
        let words = try XCTUnwrap(before.missing(in: try MoveInventory.read(old)))
        for part in ["1 ring (checkout)", "1 worktree (shop/alpha)",
                     "1 file of Naib (organizer/plan.json)", "1 file or folder (groups.json)"] {
            XCTAssertTrue(words.contains(part), "\(part) in: \(words)")
        }
        XCTAssertFalse(words.contains("session") || words.contains("conversation"), words)
    }

    func testMoreThanBeforeIsFine() throws {
        try fill()
        let before = try MoveInventory.read(old)
        try write("new", to: ".old/organizer/more.md")
        XCTAssertNil(before.missing(in: try MoveInventory.read(old)))
    }

    func testADamagedSessionListIsAnErrorThatSaysWhatToDo() throws {
        try fill()
        let file = old.appendingPathComponent("sessions.json")
        try Data(contentsOf: file).dropLast(4).write(to: file)
        XCTAssertThrowsError(try MoveInventory.read(old)) { error in
            XCTAssertEqual((error as? MoveInventory.Unreadable)?.name, "sessions.json")
            XCTAssertTrue(error.localizedDescription.contains("still works as before"), error.localizedDescription)
        }
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(atPath: file.path, withDestinationPath: "/nowhere/at-all")
        XCTAssertThrowsError(try MoveInventory.read(old), "a link that leads nowhere")
    }

    func testOtherDamagedListsAreComparedAsTheyAre() throws {
        try fill()
        for name in ["closed.json", "groups.json"] {
            let file = old.appendingPathComponent(name)
            try Data(contentsOf: file).dropLast(4).write(to: file)
        }
        let before = try MoveInventory.read(old)
        XCTAssertEqual(Set(before.damaged.keys), ["closed.json", "groups.json"])
        XCTAssertNil(before.missing(in: try MoveInventory.read(old)))
        try write("[", to: ".old/groups.json")
        XCTAssertEqual(before.missing(in: try MoveInventory.read(old)), "Missing after the move: 1 damaged list (groups.json).")
    }

    func testAClosedAgentWithoutItsWorktreeKeepsItsConversation() throws {
        let worktree = old.appendingPathComponent("worktrees/shop/gone")
        try save([], as: "sessions.json")
        try save([["id": "G", "label": "gone", "kind": "claude", "cwd": worktree.path, "agentSessionId": "talk-g"]], as: "closed.json")
        try write("talk", to: ".claude/projects/\(claudeFolder(worktree))/talk-g.jsonl")
        let before = try MoveInventory.read(old)
        XCTAssertEqual(before.conversations.keys.sorted(), ["G cwd"])
        try move(conversations: false)
        XCTAssertEqual(before.missing(in: try MoveInventory.read(new)), "Missing after the move: 1 conversation (@gone).")
    }

    func testAnEntryWithoutAnIdIsCounted() throws {
        try save([["label": "from a later build"], ["id": "A", "label": "alpha", "kind": "claude", "cwd": "~"]], as: "sessions.json")
        let before = try MoveInventory.read(old)
        XCTAssertEqual(before.unnamed, 1)
        try save([["id": "A", "label": "alpha", "kind": "claude", "cwd": "~"]], as: "sessions.json")
        XCTAssertEqual(before.missing(in: try MoveInventory.read(old)), "Missing after the move: 1 saved entry.")
    }

    func testSummaryCountsWhatIsThere() throws {
        try fill()
        XCTAssertEqual(try MoveInventory.read(old).summary, "2 makers, 1 ring and Naib are here.")
        try write("[]", to: ".old/server-outbox.json")
        XCTAssertEqual(try MoveInventory.read(old).summary,
                       "2 makers, 1 ring and Naib are here. Makers on your server stay there and aren’t counted.")
        XCTAssertEqual(MoveInventory().summary, "Your settings and files are here.")
        XCTAssertEqual(MoveInventory(sessions: ["A": .init(label: "alpha", isMaker: true)]).summary, "1 maker is here.")
    }
}
