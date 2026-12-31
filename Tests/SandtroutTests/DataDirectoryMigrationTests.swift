import XCTest
@testable import Sandtrout

/// The move of the data to the app's new name, and how the app, `ht` and the wrappers find the folder before and after.
/// Every case runs in a made-up home, never the user's. Old and new names are both set here.
final class DataDirectoryMigrationTests: XCTestCase {
    private var home: URL!
    private let fm = FileManager.default
    private let newest = ".sandtrout"
    private let old = LegacyNames.dataFolders[0], oldest = LegacyNames.dataFolders[1]
    private var swap: (String, String) -> Int32 = DataDirectoryMigration.exchangeNames

    override func setUpWithError() throws {
        let place = fm.temporaryDirectory.appendingPathComponent("move-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: place, withIntermediateDirectories: true)
        // As Claude Code sees it: the temporary folder is itself behind a link on a Mac.
        home = URL(fileURLWithPath: try XCTUnwrap(realpath(place.path, nil).map { String(cString: $0) }), isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.path)
        try? fm.removeItem(at: home)
    }

    // MARK: - A made-up home

    private func migration() -> DataDirectoryMigration {
        var migration = DataDirectoryMigration(home: home)
        migration.names = .init(folder: newest, oldFolders: LegacyNames.dataFolders, cache: "Sandtrout/cef",
                                oldCaches: LegacyNames.browserCaches, support: "Sandtrout", oldSupport: LegacyNames.supportFolders)
        migration.exchange = swap
        return migration
    }

    private func at(_ path: String) -> URL { home.appendingPathComponent(path) }
    private func exists(_ path: String) -> Bool { fm.fileExists(atPath: at(path).path) }
    private func text(_ path: String) -> String? { try? String(contentsOf: at(path), encoding: .utf8) }
    private func target(_ path: String) -> String? { try? fm.destinationOfSymbolicLink(atPath: at(path).path) }
    private func claude(_ path: String) -> String { AgentTranscript.projectFolder(at(path).path) }

    private func write(_ text: String, to path: String) throws {
        try fm.createDirectory(at: at(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: at(path))
    }

    private func link(_ path: String, to target: URL) throws {
        try fm.createSymbolicLink(atPath: at(path).path, withDestinationPath: target.path)
    }

    /// The owner's case: ~/.hyperterm leads to ~/.sandtrout, a worktree was saved under each name, and the leader has its own
    /// conversation in every account.
    private func fill(_ folder: String) throws {
        let sessions: [[String: Any]] = [
            ["id": "A", "label": "alpha", "kind": "claude", "cwd": at("\(old)/worktrees/shop/a").path, "agentSessionId": "talk-a"],
            ["id": "B", "label": "bravo", "kind": "claude", "cwd": at("\(oldest)/worktrees/shop/b").path, "agentSessionId": "talk-b"],
            ["id": "S", "label": "naib", "kind": "claude", "cwd": at("\(old)/organizer").path, "agentSessionId": "talk-s",
             "organizer": true, "account": "work"],
        ]
        try write(String(decoding: try JSONSerialization.data(withJSONObject: sessions), as: UTF8.self), to: "\(folder)/sessions.json")
        try write("secret", to: "\(folder)/hook-secret.json")
        for name in ["a", "b"] { try write(name, to: "\(folder)/worktrees/shop/\(name)/file") }
        try write("{}", to: "\(folder)/organizer/plan.json")
        let work = "\(folder)/accounts/claude/work/projects"
        try write("s", to: "\(work)/\(claude("\(folder)/organizer"))/talk-s.jsonl")
        try write("a", to: ".claude/projects/\(claude("\(folder)/worktrees/shop/a"))/talk-a.jsonl")
        try write("b", to: ".claude/projects/\(claude("\(folder)/worktrees/shop/b"))/talk-b.jsonl")
        try write("other", to: ".claude/projects/\(claude("\(old)-dev/x"))/talk.jsonl")
        try write("other", to: "\(old)-dev/sessions.json")
        try write("cef", to: "Library/Caches/\(LegacyNames.browserCaches[0])/big")
        try write("site", to: "Library/Application Support/\(LegacyNames.supportFolders[0])/file")
    }

    private func fillAsOwner() throws {
        try fill(old)
        try link(oldest, to: at(old))
    }

    @discardableResult
    private func move(_ change: (inout DataDirectoryMigration) -> Void = { _ in }) throws -> [String] {
        var migration = migration()
        change(&migration)
        // As at every launch.
        migration.straightenLinks()
        return try migration.run(migration.need()).notes
    }

    /// In words with places inside the home folder: whether a URL ends in a slash depends on when it was made.
    private func need(_ other: DataDirectoryMigration? = nil) -> String {
        func name(_ path: String) -> String { String(path.dropFirst(home.path.count + 1)) }
        switch (other ?? migration()).need() {
        case .nothing: return "nothing"
        case .move(let from): return "move \(name(from.path))"
        case .link(let from, let target): return "link \(name(from.path)) \(name(target.path))"
        case .unreachable(let link, let target): return "unreachable \(name(link.path)) \(name(target))"
        case .both(let old): return "both \(name(old.path))"
        }
    }

    private func used(_ current: String) -> String {
        ControlPaths.resolveSupportDirectory(home: home, environment: [:], current: current).lastPathComponent
    }

    /// Everything a person or an agent has must be reachable, whatever the state of the move.
    private func checkReachable(_ at: String, line: UInt = #line) {
        // The older app only looks for its own names, the new one for all.
        for current in [old, newest] {
            XCTAssertTrue(exists("\(used(current))/sessions.json"), "\(at): \(current) opens empty", line: line)
        }
        for folder in LegacyNames.dataFolders {
            XCTAssertEqual(text("\(folder)/worktrees/shop/a/file"), "a", at, line: line)
            XCTAssertEqual(text("\(folder)/worktrees/shop/b/file"), "b", at, line: line)
        }
        XCTAssertEqual(text(".claude/projects/\(claude("\(old)-dev/x"))/talk.jsonl"), "other", at, line: line)
        // `claude --resume` looks under the real path of the folder.
        let real = realpath(self.at(old).path, nil).map { URL(fileURLWithPath: String(cString: $0)).lastPathComponent } ?? ""
        for name in ["a", "b"] {
            XCTAssertEqual(text(".claude/projects/\(claude("\(real)/worktrees/shop/\(name)"))/talk-\(name).jsonl"), name, at, line: line)
        }
        XCTAssertEqual(text("\(real)/accounts/claude/work/projects/\(claude("\(real)/organizer"))/talk-s.jsonl"), "s", at, line: line)
    }

    private func checkMoved(_ at: String = "", line: UInt = #line) {
        checkReachable(at, line: line)
        XCTAssertNil(target(newest), at, line: line)
        for folder in LegacyNames.dataFolders { XCTAssertEqual(target(folder), self.at(newest).path, at, line: line) }
        XCTAssertEqual(text("Library/Caches/Sandtrout/cef/big"), "cef", at, line: line)
        XCTAssertEqual(text("Library/Application Support/Sandtrout/file"), "site", at, line: line)
        XCTAssertEqual(need(), "nothing", at, line: line)
        XCTAssertNil(migration().finishCheck(), at, line: line)
    }

    /// The names of all checkpoints of a move that works, in their order.
    private func checkpoints() throws -> [String] {
        var names: [String] = []
        try move { $0.checkpoint = { names.append($0) } }
        return names
    }

    private func again() throws {
        try tearDownWithError()
        try setUpWithError()
    }

    // MARK: - It works

    func testFreshInstallHasNothingToMove() throws {
        XCTAssertEqual(need(), "nothing")
        XCTAssertEqual(try move(), [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: home.path), [])
        XCTAssertEqual(used(newest), newest)
    }

    func testTheOwnersCase() throws {
        try fillAsOwner()
        let number = try fm.attributesOfItem(atPath: at(old).path)[.systemFileNumber] as? Int
        XCTAssertEqual(need(), "move \(old)")
        XCTAssertEqual(try move(), [])
        checkMoved()
        // Renamed in place, not copied.
        XCTAssertEqual(try fm.attributesOfItem(atPath: at(newest).path)[.systemFileNumber] as? Int, number)
        XCTAssertEqual(text("\(old)-dev/sessions.json"), "other")
    }

    func testOnlyTheOldestName() throws {
        try fill(oldest)
        try move()
        // An older app opened by mistake finds the data under its own name.
        checkMoved()
    }

    /// Between two names that are the same, as before the rename, nothing may happen.
    func testTheSameNameTwiceMovesNothing() throws {
        try fillAsOwner()
        var same = migration()
        same.names = .init(folder: old, cache: LegacyNames.browserCaches[0], support: LegacyNames.supportFolders[0])
        XCTAssertEqual(need(same), "nothing")
    }

    // MARK: - It stops at any point

    func testACrashAtEveryPoint() throws {
        try fillAsOwner()
        let names = try checkpoints()
        XCTAssertTrue(names.contains("backup") && names.contains("exchange \(newest)") && names.last == "check", "\(names)")
        for index in names.indices {
            try again()
            try fillAsOwner()
            var seen = -1
            XCTAssertThrowsError(try move { $0.checkpoint = { _ in seen += 1; if seen == index { throw CancellationError() } } })
            checkReachable("stopped at \(names[index])")
            // The older app is opened in between, and saves.
            try write(try XCTUnwrap(text("\(used(old))/sessions.json")), to: "\(used(old))/sessions.json")
            XCTAssertNoThrow(try move(), names[index])
            checkMoved("after \(names[index])")
        }
    }

    func testAFailureAtEveryPointPutsEverythingBack() throws {
        try fillAsOwner()
        let names = try checkpoints()
        for index in names.indices {
            try again()
            try fillAsOwner()
            let before = try picture()
            var seen = -1
            XCTAssertThrowsError(try move { $0.checkpoint = { _ in seen += 1; if seen == index { throw DataDirectoryMigration.Failure(reason: "x") } } }) {
                XCTAssertEqual($0 as? DataDirectoryMigration.Failure, .init(reason: "x"), names[index])
            }
            XCTAssertEqual(try picture(), before, names[index])
            checkReachable("failed at \(names[index])")
        }
    }

    func testAnExchangeThatFailsPutsEverythingBack() throws {
        for failing in 1...20 {
            try again()
            try fillAsOwner()
            let before = try picture(), swap = swap
            var count = 0, failed = false
            do {
                try move { $0.exchange = { one, other in
                    count += 1
                    if count == failing { failed = true; return EPERM }
                    return swap(one, other)
                } }
            } catch { XCTAssertEqual((error as? DataDirectoryMigration.Failure)?.isUndone, true) }
            guard failed else { return XCTAssertGreaterThan(failing, 5) }
            XCTAssertEqual(try picture(), before)
        }
    }

    /// Every path in the home folder with what is there, without the backups.
    private func picture() throws -> [String] {
        let all = try XCTUnwrap(fm.enumerator(atPath: home.path)).compactMap { $0 as? String }
        return all.filter { !$0.contains(" backup") }.map { "\($0) \(target($0) ?? "") \(text($0) ?? "")" }.sorted()
    }

    /// Killed after the last exchange, the comparison is still owed.
    func testTheNextLaunchFinishesTheCheck() throws {
        try fillAsOwner()
        XCTAssertThrowsError(try move { $0.checkpoint = { if $0 == "check" { throw CancellationError() } } })
        XCTAssertEqual(need(), "nothing")
        try fm.removeItem(at: at("\(newest)/worktrees/shop/b"))
        XCTAssertTrue(try XCTUnwrap(migration().finishCheck()).contains("shop/b"))
        XCTAssertNil(migration().finishCheck(), "said twice")
    }

    func testSomethingMissingPutsEverythingBack() throws {
        try fillAsOwner()
        let before = try picture()
        XCTAssertThrowsError(try move { migration in
            let new = newest
            migration.inventory = { folder in
                var found = try MoveInventory.read(folder)
                if folder.lastPathComponent == new { found.sessions["B"] = nil }
                return found
            }
        }) { XCTAssertTrue((($0 as? DataDirectoryMigration.Failure)?.reason ?? "").contains("bravo")) }
        XCTAssertEqual(try picture(), before)
    }

    func testObstaclesAreFoundBeforeAnythingMoves() throws {
        try fillAsOwner()
        let before = try picture()
        var points: [String] = []
        XCTAssertThrowsError(try move { $0.obstacles = { _, _ in ["One.", "Two."] }; $0.checkpoint = { points.append($0) } }) {
            XCTAssertEqual($0 as? DataDirectoryMigration.Failure, .init(reason: "One.\nTwo."))
        }
        XCTAssertEqual(points, [])
        XCTAssertEqual(try picture(), before)
    }

    // MARK: - What the disk can look like

    func testDataOnAnotherDiskStaysThere() throws {
        let disk = at("disk/data")
        try fill("disk/data")
        try link(old, to: disk)
        XCTAssertEqual(need(), "link \(old) disk/data")
        // The worktrees keep their real path, and so do the conversations.
        try move()
        XCTAssertEqual(target(newest), disk.path)
        XCTAssertEqual(target(old), disk.path)
        XCTAssertEqual(text(".claude/projects/\(claude("disk/data/worktrees/shop/a"))/talk-a.jsonl"), "a")
        XCTAssertEqual(need(), "nothing")
    }

    /// Opened empty, the app would save an empty list, and that would later pass for the user's work.
    func testADiskThatIsNotConnected() throws {
        try fill("disk/data")
        try link(old, to: at("disk/data"))
        try fm.moveItem(at: at("disk"), to: at("away"))
        XCTAssertEqual(need(), "unreachable \(old) disk/data")
        // Older sessions must not stand in for those.
        try write("[]", to: "\(oldest)/sessions.json")
        XCTAssertEqual(need(), "unreachable \(old) disk/data")
        try fm.moveItem(at: at("away"), to: at("disk"))
        guard case .link(_, let place) = migration().need() else { return XCTFail("the disk is back") }
        XCTAssertEqual(place.path, at("disk/data").path)
        // Nor after the move.
        try move()
        try fm.moveItem(at: at("disk"), to: at("away"))
        XCTAssertEqual(need(), "unreachable \(newest) disk/data")
    }

    func testLinksToADeletedFolderOfOursAreNoDisk() throws {
        try link(old, to: at(newest))
        try link(oldest, to: at(old))
        XCTAssertEqual(need(), "nothing")
        XCTAssertEqual(used(newest), newest)
    }

    func testANewFolderWithoutSessionsMakesRoom() throws {
        try fillAsOwner()
        try write("mine", to: "\(newest)/note.txt")
        let notes = try move()
        checkMoved()
        XCTAssertEqual(notes.count, 1)
        let aside = try XCTUnwrap(fm.contentsOfDirectory(atPath: home.path).first { $0.hasPrefix("\(newest)-") })
        XCTAssertEqual(text("\(aside)/note.txt"), "mine")
        XCTAssertTrue(notes[0].contains(aside))
    }

    func testWorkUnderBothNamesIsAsked() throws {
        try fillAsOwner()
        try write(#"[{"id": "N", "label": "new"}]"#, to: "\(newest)/sessions.json")
        let before = try picture()
        XCTAssertEqual(need(), "both \(old)")
        try move()
        XCTAssertEqual(try picture(), before)
        XCTAssertEqual(used(newest), newest)
        // The user takes the old one: the other makes room.
        let migration = migration()
        XCTAssertEqual(try migration.run(migration.taking(at(old))).notes.count, 1)
        checkMoved()
        let aside = try XCTUnwrap(fm.contentsOfDirectory(atPath: home.path).first { $0.hasPrefix("\(newest)-") })
        XCTAssertTrue(text("\(aside)/sessions.json")?.contains("new") ?? false)
    }

    /// One start of a trial build is enough for that.
    func testAnEmptyListIsNoWork() throws {
        for list in ["[]", "", "[\n]"] {
            try again()
            try fillAsOwner()
            try write(list, to: "\(newest)/sessions.json")
            XCTAssertEqual(need(), "move \(old)")
            try move()
            checkMoved(list)
        }
    }

    func testAFolderWithOnlyFinderNotesIsEmpty() throws {
        try fillAsOwner()
        try write("x", to: "\(newest)/.DS_Store")
        XCTAssertEqual(try move(), [])
        checkMoved()
    }

    func testTheFolderWithSessionsWins() throws {
        try write("x", to: "\(old)/note.txt")
        try fill(oldest)
        XCTAssertEqual(need(), "move \(oldest)")
        try move()
        XCTAssertTrue(exists("\(newest)/sessions.json"))
        XCTAssertEqual(text("\(old)/note.txt"), "x")
        XCTAssertEqual(need(), "nothing")
    }

    func testAnOldFolderWithoutASessionListStillCounts() throws {
        try write("{}", to: "\(old)/accounts/claude/work/settings.json")
        try write("x", to: "\(newest)/log.txt")
        XCTAssertEqual(need(), "move \(old)")
    }

    func testAHomeThatCannotBeWrittenStaysAsItIs() throws {
        try fillAsOwner()
        let before = try picture()
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: home.path)
        XCTAssertThrowsError(try move()) { XCTAssertEqual(($0 as? DataDirectoryMigration.Failure)?.isUndone, true) }
        XCTAssertEqual(try picture(), before)
        checkReachable("a home without rights")
    }

    func testASupportFolderThatIsThereAlreadyIsSaid() throws {
        try fillAsOwner()
        try write("new", to: "Library/Application Support/Sandtrout/file")
        try write("new", to: "Library/Caches/Sandtrout/cef/big")
        let notes = try move()
        XCTAssertEqual(notes.count, 1)
        XCTAssertTrue(notes[0].contains(LegacyNames.supportFolders[0]))
        XCTAssertEqual(text("Library/Application Support/Sandtrout/file"), "new")
        XCTAssertEqual(text("Library/Application Support/\(LegacyNames.supportFolders[0])/file"), "site")
    }

    func testAnEmptySupportFolderMakesRoom() throws {
        try fillAsOwner()
        try fm.createDirectory(at: at("Library/Application Support/Sandtrout"), withIntermediateDirectories: true)
        XCTAssertEqual(try move(), [])
        checkMoved()
    }

    // MARK: - Conversations

    private func conversation(_ folder: String) -> String { ".claude/projects/\(claude("\(folder)/worktrees/shop/a"))" }

    func testTwoFoldersOfConversationsAreCombined() throws {
        try fillAsOwner()
        try write("new", to: "\(conversation(newest))/talk-new.jsonl")
        try write("new", to: "\(conversation(newest))/memory/new.md")
        try write("old", to: "\(conversation(old))/memory/old.md")
        XCTAssertEqual(try move(), [])
        checkMoved()
        XCTAssertEqual(text("\(conversation(newest))/talk-new.jsonl"), "new")
        XCTAssertEqual(text("\(conversation(newest))/memory/new.md"), "new")
        XCTAssertEqual(text("\(conversation(newest))/memory/old.md"), "old")
    }

    /// The older app is opened after the crash, and Claude Code replaces a memory file. Then the move goes on.
    func testCombiningStoppedAnywhereGoesOn() throws {
        func fillBoth() throws {
            try fillAsOwner()
            try write("new", to: "\(conversation(newest))/talk-new.jsonl")
            for folder in [old, newest] { try write("same", to: "\(conversation(folder))/memory/MEMORY.md") }
            try write("b", to: ".claude/projects/\(claude("\(oldest)/worktrees/shop/b"))/talk-older.jsonl")
        }
        try fillBoth()
        let names = try checkpoints()
        XCTAssertTrue(names.contains { $0.hasPrefix("combined ") })
        for index in names.indices {
            for isCrash in [true, false] {
                try again()
                try fillBoth()
                let before = try picture()
                var seen = -1
                XCTAssertThrowsError(try move { $0.checkpoint = { _ in
                    seen += 1
                    if seen == index { throw isCrash ? CancellationError() : DataDirectoryMigration.Failure(reason: "x") }
                } })
                checkReachable(names[index])
                if !isCrash { XCTAssertEqual(try picture(), before, names[index]) }
                let real = URL(fileURLWithPath: String(cString: try XCTUnwrap(realpath(at(old).path, nil)))).lastPathComponent
                // Before they are one, a change to one of them is a clash of its own.
                let isOne = exists("\(conversation(real))/talk-new.jsonl"), memory = isOne ? "changed" : "same"
                try fm.removeItem(at: at("\(conversation(real))/memory/MEMORY.md"))
                try write(memory, to: "\(conversation(real))/memory/MEMORY.md")
                XCTAssertNoThrow(try isCrash ? move() : [], names[index])
                guard isCrash else { continue }
                checkMoved(names[index])
                XCTAssertEqual(text("\(conversation(newest))/memory/MEMORY.md"), memory, names[index])
                XCTAssertEqual(text("\(conversation(newest))/talk-new.jsonl"), "new", names[index])
                XCTAssertEqual(text(".claude/projects/\(claude("\(newest)/worktrees/shop/b"))/talk-older.jsonl"), "b", names[index])
                let left = try fm.contentsOfDirectory(atPath: at(".claude/projects").path).filter { $0.hasPrefix(".") }
                XCTAssertEqual(left, [], names[index])
            }
        }
    }

    /// Two different files with one name: the agent would lose one, so nothing moves.
    func testAClashOfASavedAgentPutsEverythingBack() throws {
        try fillAsOwner()
        try write("another", to: "\(conversation(newest))/talk-a.jsonl")
        let before = try picture()
        XCTAssertThrowsError(try move()) { XCTAssertTrue((($0 as? DataDirectoryMigration.Failure)?.reason ?? "").contains("@alpha")) }
        XCTAssertEqual(try picture(), before)
    }

    /// Common with dotfiles kept elsewhere.
    func testALinkedProjectsFolder() throws {
        try fillAsOwner()
        try fm.createDirectory(at: at("dotfiles"), withIntermediateDirectories: true)
        try fm.moveItem(at: at(".claude/projects"), to: at("dotfiles/projects"))
        try link(".claude/projects", to: at("dotfiles/projects"))
        // An account may share it.
        try write("{}", to: "\(old)/accounts/claude/shared/settings.json")
        try link("\(old)/accounts/claude/shared/projects", to: at(".claude/projects"))
        XCTAssertEqual(try move(), [])
        checkMoved()
    }

    func testLongAndUnusualNames() throws {
        try fillAsOwner()
        for name in [String(repeating: "long", count: 50), "fish 🐟"] {
            let path = "worktrees/shop/\(name)"
            try write("x", to: "\(old)/\(path)/file")
            try write("[\(#"{"id": "L", "label": "long", "kind": "claude", "agentSessionId": "talk-l", "cwd": "\#(at("\(old)/\(path)").path)"}"#)]",
                      to: "\(old)/sessions.json")
            let before = try XCTUnwrap(ClaudeFolders.claudeFolder(for: at("\(old)/\(path)").path))
            try write("talk", to: ".claude/projects/\(before)/talk-l.jsonl")
            XCTAssertEqual(try move(), [], name)
            let after = try XCTUnwrap(ClaudeFolders.claudeFolder(for: at("\(newest)/\(path)").path))
            XCTAssertEqual(text(".claude/projects/\(after)/talk-l.jsonl"), "talk", name)
            try again()
            try fillAsOwner()
        }
    }

    // MARK: - Backup

    func testEachTryHasItsOwnBackupWithoutSecrets() throws {
        try fillAsOwner()
        let good = text("\(old)/sessions.json")
        XCTAssertThrowsError(try move { $0.checkpoint = { if $0 == "check" { throw DataDirectoryMigration.Failure(reason: "x") } } })
        try write("[]", to: "\(old)/sessions.json")
        try move { $0.settings = ["theme": "dark"] }
        let backups = "Library/Application Support/Sandtrout backup"
        let folders = try fm.contentsOfDirectory(atPath: at(backups).path)
        XCTAssertEqual(folders.count, 2)
        XCTAssertEqual(Set(folders.map { text("\(backups)/\($0)/sessions.json") }), [good, "[]"])
        for folder in folders {
            XCTAssertFalse(exists("\(backups)/\(folder)/hook-secret.json"))
            XCTAssertEqual(try fm.attributesOfItem(atPath: at("\(backups)/\(folder)").path)[.posixPermissions] as? Int, 0o700)
        }
    }

    func testAFileThatCannotBeReadIsLeftOutAndSaid() throws {
        try fillAsOwner()
        try write("{}", to: "\(old)/notes.json")
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: at("\(old)/notes.json").path)
        let notes = try move()
        XCTAssertEqual(notes.count, 1)
        XCTAssertTrue(notes[0].contains("notes.json"))
        checkMoved()
    }

    // MARK: - What finds the folder

    func testHTHomeWins() {
        XCTAssertEqual(ControlPaths.resolveSupportDirectory(home: home, environment: ["HT_HOME": "/tmp/dev"]).path, "/tmp/dev")
    }

    /// Labels on boxes, Keychain accounts and ssh sockets hold this path. Changed, this Mac wouldn't know its own.
    func testThisMacsIdentityDoesNotFollowTheFolder() throws {
        let before = LegacyNames.identityPath(home: home, environment: [:])
        XCTAssertEqual(before, at(old).path)
        try fillAsOwner()
        try move()
        XCTAssertEqual(LegacyNames.identityPath(home: home, environment: [:]), before)
        XCTAssertEqual(LegacyNames.identityPath(home: home, environment: ["HT_HOME": "/tmp/dev"]), "/tmp/dev")
    }

    func testProjectConfigPrefersTheNewFileName() throws {
        try write(#"{"dev":"old"}"#, to: "\(oldest).json")
        XCTAssertEqual(ProjectConfig.load(for: home.path)?.dev, "old")
        try write(#"{"dev":"new"}"#, to: "\(ControlPaths.directoryName).json")
        XCTAssertEqual(ProjectConfig.load(for: home.path)?.dev, "new")
    }

    func testWorktreesMadeBeforeTheMoveStillCount() {
        let folders = ([newest] + LegacyNames.dataFolders).map { "/Users/u/\($0)" }
        for folder in folders { XCTAssertTrue(WorktreeJanitor.isAgentWorktree("\(folder)/worktrees/app/alpha", folders: folders)) }
        XCTAssertFalse(WorktreeJanitor.isAgentWorktree("/Users/u/Code/app", folders: folders))
        XCTAssertFalse(WorktreeJanitor.isAgentWorktree("/Users/u/\(old)-dev/worktrees/app/alpha", folders: folders))
    }

    func testNoBinFolderOfOursIsAnInstalledCLI() {
        let folders = ([newest] + LegacyNames.dataFolders).map { "/Users/me/\($0)/bin" }
        let executables = Set(folders.map { "\($0)/claude" })
        XCTAssertEqual(InstalledAgents.installed([.claude], path: folders.joined(separator: ":"), skipping: folders,
                                                 isExecutable: executables.contains), [])
    }

    /// The wrappers find the folder as the app does, and take every bin folder of ours off PATH: `claude` in a wrapper must
    /// never find the wrapper again through an old name.
    func testWrapperPreludeAgreesWithTheApp() throws {
        let names = [ControlPaths.directoryName] + LegacyNames.dataFolders
        func run(_ setup: String = "") throws -> String {
            let process = Process(), out = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", setup + "\n" + AgentIntegration.wrapperPrelude + "\nprintf '%s|%s' \"$HT_DIR\" \"$PATH\"\n"]
            process.environment = ["HOME": home.path, "PATH": names.map { at("\($0)/bin").path }.joined(separator: ":") + ":/usr/bin:/bin"]
            process.standardOutput = out
            try process.run()
            process.waitUntilExit()
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        func check(line: UInt = #line) throws {
            XCTAssertEqual(try run(), "\(at(used(ControlPaths.directoryName)).path)|/usr/bin:/bin", line: line)
        }
        try check()
        try fm.createDirectory(at: at(oldest), withIntermediateDirectories: true)
        try check()
        try write("{}", to: "\(old)/accounts/x")
        try check()
        try write("[]", to: "\(oldest)/sessions.json")
        try check()
        try write(#"[{"id": "A"}]"#, to: "\(oldest)/sessions.json")
        try check()
        XCTAssertEqual(try run("HT_HOME=/tmp/dev"), "/tmp/dev|/usr/bin:/bin")
    }

    /// Programs outside the app call `ht` by the oldest name, through two links and without a variable of ours.
    func testHtRunsThroughEveryOldName() throws {
        try fillAsOwner()
        try write("#!/bin/sh\necho here\n", to: "\(old)/bin/ht")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: at("\(old)/bin/ht").path)
        try move()
        for folder in [newest] + LegacyNames.dataFolders {
            let process = Process(), out = Pipe()
            process.executableURL = at("\(folder)/bin/ht")
            process.environment = [:]
            process.standardOutput = out
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), "here\n", folder)
        }
    }

    @MainActor
    func testATestHostNeverMoves() {
        // It would read the real home; under XCTest it must return before touching it.
        MoveToNewName.runAtLaunch(environment: ["XCTestConfigurationFilePath": "/x"])
    }
}
