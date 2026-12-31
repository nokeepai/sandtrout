import XCTest
@testable import Sandtrout

/// Whatever makes the move fail must show up in the obstacles first, or the user meets it at every start. Each made-up
/// home is looked at and then really moved, and the two answers are compared.
final class MoveAgreementTests: XCTestCase {
    private let fm = FileManager.default
    private var home: URL!
    private let old = LegacyNames.dataFolders[0], new = ".sandtrout"
    private func at(_ path: String) -> URL { home.appendingPathComponent(path) }
    private func claude(_ path: String) -> String { ClaudeFolders.claudeFolder(for: at(path).path) ?? "" }
    private func close(_ path: String, _ rights: Int = 0) throws { try fm.setAttributes([.posixPermissions: rights], ofItemAtPath: at(path).path) }

    private func write(_ text: String, to path: String) throws {
        try fm.createDirectory(at: at(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: at(path))
    }

    private func link(_ path: String, to other: String) throws {
        try fm.createSymbolicLink(atPath: at(path).path, withDestinationPath: at(other).path)
    }

    private func save(_ folders: [String], as name: String) throws {
        let list = folders.map { ["id": $0, "label": "agent", "kind": "claude", "cwd": at("\(old)/\($0)").path, "agentSessionId": "talk"] }
        try write(String(decoding: try JSONSerialization.data(withJSONObject: list), as: UTF8.self), to: "\(old)/\(name)")
        for folder in folders { try write(folder, to: ".claude/projects/\(claude("\(old)/\(folder)"))/talk.jsonl") }
    }

    private func fill() throws {
        for name in ["a", "b"] { try write(name, to: "\(old)/worktrees/shop/\(name)/file") }
        try write("{}", to: "\(old)/organizer/plan.json")
        try save(["worktrees/shop/a", "worktrees/shop/b", "organizer"], as: "sessions.json")
        try save(["worktrees/shop/deleted"], as: "closed.json")
        try write("[]", to: "\(old)/groups.json")
        try write("cef", to: "Library/Caches/\(LegacyNames.browserCaches[0])/big")
        try write("x", to: "Library/Application Support/\(LegacyNames.supportFolders[0])/file")
        try link(LegacyNames.dataFolders[1], to: old)
    }

    private lazy var homes: [(name: String, isMoved: Bool, change: () throws -> Void)] = [
        ("plain", true, {}),
        ("closed home", false, { [self] in try close("", 0o555) }),
        ("closed projects", false, { [self] in try close(".claude/projects", 0o555) }),
        ("closed Application Support", false, { [self] in try close("Library/Application Support", 0o555) }),
        ("closed caches", false, { [self] in try close("Library/Caches", 0o555) }),
        ("sessions nobody may read", false, { [self] in try close("\(old)/sessions.json") }),
        ("damaged sessions", false, { [self] in try write("[{", to: "\(old)/sessions.json") }),
        ("damaged closed list", true, { [self] in try write("[{", to: "\(old)/closed.json") }),
        ("damaged rings", true, { [self] in try write("\0\0", to: "\(old)/groups.json") }),
        ("a worktree folder nobody may read", false, { [self] in
            try fm.createDirectory(at: at("\(old)/worktrees/shut"), withIntermediateDirectories: true)
            try close("\(old)/worktrees/shut")
        }),
        ("a leader's folder nobody may read", false, { [self] in
            try fm.createDirectory(at: at("\(old)/organizer/shut"), withIntermediateDirectories: true)
            try close("\(old)/organizer/shut")
        }),
        ("projects behind a link", true, { [self] in
            try fm.moveItem(at: at(".claude/projects"), to: at("dotfiles"))
            try link(".claude/projects", to: "dotfiles")
        }),
        ("another conversation under the new name", true, { [self] in
            try write("new", to: ".claude/projects/\(claude("\(new)/worktrees/shop/a"))/other.jsonl")
        }),
        ("the same conversation under both names", true, { [self] in
            try write("worktrees/shop/a", to: ".claude/projects/\(claude("\(new)/worktrees/shop/a"))/talk.jsonl")
        }),
        ("two different conversations under one name", false, { [self] in
            try write("different", to: ".claude/projects/\(claude("\(new)/worktrees/shop/a"))/talk.jsonl")
        }),
        ("a long path", true, { [self] in try save([longFolder], as: "sessions.json") }),
        ("an emoji", true, { [self] in try save(["worktrees/\u{1F41F}/a"], as: "sessions.json") }),
        ("a file at the new name", true, { [self] in try write("x", to: new) }),
        ("a Finder file at the new name", true, { [self] in try write("x", to: "\(new)/.DS_Store") }),
        ("data behind a link", true, { [self] in
            try fm.moveItem(at: at(old), to: at("disk"))
            try link(old, to: "disk")
        }),
    ]

    private var longFolder: String { "worktrees/" + [String](repeating: String(repeating: "long-", count: 15), count: 3).joined(separator: "/") }

    func testWhatStopsTheMoveIsSaidBefore() throws {
        for (name, isMoved, change) in homes {
            let place = fm.temporaryDirectory.appendingPathComponent("agree-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: place, withIntermediateDirectories: true)
            home = URL(fileURLWithPath: try XCTUnwrap(realpath(place.path, nil).map { String(cString: $0) }), isDirectory: true)
            defer { open(home) }
            try fill()
            try change()
            var move = DataDirectoryMigration(home: home)
            move.names = .init(folder: new, oldFolders: LegacyNames.dataFolders, cache: "Sandtrout/cef",
                               oldCaches: LegacyNames.browserCaches, support: "Sandtrout", oldSupport: LegacyNames.supportFolders)
            let need = move.need(), said = try MoveObstacles.find(at(old), at(new))
            // Without them, to see what the move itself does.
            move.obstacles = { _, _ in [] }
            var failure: String?
            do { _ = try move.run(need) } catch { failure = (error as? DataDirectoryMigration.Failure)?.reason ?? "\(error)" }
            XCTAssertEqual(said.isEmpty, failure == nil, "\(name): said \(said), then \(failure ?? "it worked")")
            XCTAssertEqual(said.isEmpty, isMoved, "\(name): \(said)")
            XCTAssertEqual(MoveInventory.realPath(at(old).path) == MoveInventory.realPath(at(new).path), failure == nil, "\(name): \(need)")
        }
    }

    /// Gives every folder its rights back, so that it can be removed.
    private func open(_ folder: URL) {
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        for path in ["Library/Caches", "Library/Application Support", ".claude/projects", "\(old)/worktrees/shut", "\(old)/organizer/shut",
                     "\(new)/worktrees/shut", "\(new)/organizer/shut"] {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.appendingPathComponent(path).path)
        }
        try? fm.removeItem(at: folder)
    }
}
