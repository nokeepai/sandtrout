import Foundation

// rebrand:keep-start: moves a made-up home from the old names to the new one, before and after the script ran

// The program of scripts/rehearse-move.sh, which compiles it with the real move files. `all` builds a home, runs the
// move in a process of its own for each way it can end, and compares.

let newest = ".sandtrout", old = ".tako", oldest = ".hyperterm"
let fm = FileManager.default
let arguments = CommandLine.arguments
guard arguments.count >= 4 else { fatalError("Started by scripts/rehearse-move.sh") }

#if canImport(Glibc)
import Glibc
@_silgen_name("renameat2") func renameat2(_: Int32, _: UnsafePointer<CChar>, _: Int32, _: UnsafePointer<CChar>, _: UInt32) -> Int32
/// Only to try this program without a Mac.
let exchange: (String, String) -> Int32 = { renameat2(AT_FDCWD, $0, AT_FDCWD, $1, 2) == 0 ? 0 : errno }
#else
/// The one of the move itself: macOS' renamex_np.
let exchange = DataDirectoryMigration.exchangeNames
#endif

func migration(_ home: URL) -> DataDirectoryMigration {
    var migration = DataDirectoryMigration(home: home)
    migration.names = .init(folder: newest, oldFolders: [old, oldest], cache: "Sandtrout/cef", oldCaches: ["Tako/cef", "Hyperterm/cef"],
                            support: "Sandtrout", oldSupport: ["Tako", "Hyperterm"])
    migration.exchange = exchange
    return migration
}

// MARK: - One move, in a process of its own

/// Prints each step, then "moved" or "failed <undone?> <reason>".
func moveOnce(_ home: URL, how: String, at index: Int) {
    setvbuf(stdout, nil, _IONBF, 0)
    var migration = migration(home), step = -1, swaps = -1
    migration.checkpoint = { name in
        print("step \(name)")
        step += 1
        guard step == index else { return }
        if how == "kill" { kill(getpid(), SIGKILL) }
        if how == "fail" { throw DataDirectoryMigration.Failure(reason: "asked to fail") }
    }
    migration.exchange = { one, other in
        swaps += 1
        if how == "refuse", swaps == index { return EPERM }
        return exchange(one, other)
    }
    // As MoveToNewName.runAtLaunch: what a crash left unchecked is checked once there is nothing to move.
    let need = migration.need()
    if need == .nothing {
        migration.straightenLinks()
        return print(migration.finishCheck().map { "missing \($0)" } ?? "moved")
    }
    do {
        let notes = try migration.run(need).notes
        notes.forEach { print("note \($0)") }
        print("moved")
    } catch {
        let failure = error as? DataDirectoryMigration.Failure
        print("failed \(failure?.isUndone == true) \(failure?.reason ?? "\(error)")")
    }
}

struct Outcome {
    var lines: [String] = []
    var wasKilled = false
    var steps: [String] { lines.filter { $0.hasPrefix("step ") }.map { String($0.dropFirst(5)) } }
    /// The last line that isn't a step.
    var end: String { lines.last { !$0.hasPrefix("step ") } ?? "" }
}

func run(_ program: String, _ arguments: [String], in folder: URL? = nil, environment: [String: String]? = nil) throws -> (text: String, process: Process) {
    let process = Process(), out = Pipe()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = arguments
    process.currentDirectoryURL = folder
    process.environment = environment
    process.standardOutput = out
    try process.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (String(decoding: data, as: UTF8.self), process)
}

// MARK: - The rehearsal

struct Wrong: Error, CustomStringConvertible { let description: String }

struct Rehearsal {
    /// A saved session with its conversation. `place` is inside the data folder.
    struct Talk { let id: String, label: String, place: String, account: String? }

    let home: URL
    let git: String
    let gitEnvironment: [String: String]
    let work = URL(fileURLWithPath: arguments[2], isDirectory: true)
    static let talks = [
        Talk(id: "A", label: "alpha", place: "worktrees/shop/alpha", account: nil),
        Talk(id: "B", label: "bravo", place: "worktrees/shop/bravo", account: "work"),
        Talk(id: "L", label: "long", place: "worktrees/shop/" + String(repeating: "long", count: 45), account: nil),
        Talk(id: "E", label: "fish", place: "worktrees/shop/fish 🐟", account: nil),
        Talk(id: "S", label: "sumi", place: "organizer", account: "work"),
    ]

    init(git: String) {
        home = work.appendingPathComponent("home", isDirectory: true)
        self.git = git
        gitEnvironment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null",
                          "GIT_OPTIONAL_LOCKS": "0", "GIT_AUTHOR_NAME": "a", "GIT_AUTHOR_EMAIL": "a@example.com",
                          "GIT_COMMITTER_NAME": "a", "GIT_COMMITTER_EMAIL": "a@example.com"]
    }

    func at(_ path: String) -> URL { home.appendingPathComponent(path) }

    func write(_ text: String, _ path: String) throws {
        try fm.createDirectory(at: at(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: at(path))
    }

    func text(_ path: String) -> String? { (try? Data(contentsOf: at(path))).map { String(decoding: $0, as: UTF8.self) } }

    @discardableResult
    func git(_ arguments: String..., in folder: String) throws -> String {
        let (text, process) = try run(git, arguments, in: at(folder), environment: gitEnvironment)
        guard process.terminationStatus == 0 else { throw Wrong(description: "git \(arguments.joined(separator: " ")) failed in \(folder)") }
        return text
    }

    /// Where Claude Code looks for a conversation when the data folder is `folder`.
    func conversation(_ talk: Talk, in folder: String) throws -> String {
        guard let name = ClaudeFolders.claudeFolder(for: at("\(folder)/\(talk.place)").path) else { throw Wrong(description: "no name for \(talk.label)") }
        return (talk.account.map { "\(folder)/accounts/claude/\($0)" } ?? ".claude") + "/projects/\(name)"
    }

    // MARK: A made-up home

    func build(hasBoth: Bool) throws {
        guard home.path.hasPrefix(work.path + "/") else { throw Wrong(description: "not a made-up home") }
        if (try? fm.attributesOfItem(atPath: home.path)) != nil { try fm.removeItem(at: home) }
        try write("one\n", "Code/shop/file.txt")
        try git("init", "-q", in: "Code/shop")
        try git("add", ".", in: "Code/shop")
        try git("commit", "-q", "-m", "one", in: "Code/shop")
        try git("worktree", "add", "-q", "-b", "alpha", at("\(old)/worktrees/shop/alpha").path, in: "Code/shop")
        try write("unsaved\n", "\(old)/worktrees/shop/alpha/file.txt")
        try write("new\n", "\(old)/worktrees/shop/alpha/new.txt")

        let sessions: [[String: Any]] = Self.talks.map { talk in
            var saved: [String: Any] = ["id": talk.id, "label": talk.label, "kind": "claude", "cwd": at("\(old)/\(talk.place)").path,
                                        "agentSessionId": "talk-\(talk.id)"]
            saved["account"] = talk.account
            if talk.place == "organizer" { saved["organizer"] = true }
            return saved
        }
        for (name, list) in [("sessions", sessions), ("groups", [["id": "G", "name": "the shop", "members": ["A", "B"]]]),
                             ("closed", [["id": "C", "label": "closed", "kind": "shell", "cwd": at("Code/shop").path]])] {
            try write(String(decoding: try JSONSerialization.data(withJSONObject: list, options: .sortedKeys), as: UTF8.self), "\(old)/\(name).json")
        }
        for talk in Self.talks {
            if talk.label != "alpha" { try write("work of \(talk.label)", "\(old)/\(talk.place)/notes.md") }
            try write("talk of \(talk.label)", "\(conversation(talk, in: old))/talk-\(talk.id).jsonl")
            try write("memory of \(talk.label)", "\(conversation(talk, in: old))/memory/MEMORY.md")
            // A trial of the new app talked there as well.
            if hasBoth, talk.account == nil {
                try write("later talk of \(talk.label)", "\(conversation(talk, in: newest))/talk-later.jsonl")
                try write("memory of \(talk.label)", "\(conversation(talk, in: newest))/memory/MEMORY.md")
            }
        }
        try write("somebody else's talk", ".claude/projects/\(ClaudeFolders.claudeFolder(for: at("\(old)-dev/x").path) ?? "")/talk.jsonl")
        try write("made-up secret", "\(old)/hook-secret.json")
        try write("browser", "Library/Caches/Tako/cef/big")
        try write("logins", "Library/Application Support/Tako/file")
        try fm.createSymbolicLink(atPath: at(oldest).path, withDestinationPath: at(old).path)
    }

    // MARK: What is there

    /// Every path but the backups and git's own records, with its kind, rights, content and number on the disk.
    func picture() throws -> [String: String] {
        guard let all = fm.enumerator(atPath: home.path) else { throw Wrong(description: "the home can't be listed") }
        var found: [String: String] = [:]
        for case let path as String in all where !path.hasPrefix("Library/Application Support/Sandtrout backup") && !path.contains("/.git/") {
            let facts = try fm.attributesOfItem(atPath: at(path).path), kind = facts[.type] as? FileAttributeType
            var words = "\(kind?.rawValue ?? "?") \(facts[.posixPermissions] ?? "")"
            if kind == .typeSymbolicLink { words = "link \(try fm.destinationOfSymbolicLink(atPath: at(path).path))" }
            if kind == .typeRegular { words += " \(facts[.systemFileNumber] ?? "") \(text(path) ?? "unreadable")" }
            found[path] = words
        }
        return found
    }

    /// Whatever the state of the move: both apps find the list, Claude Code finds every conversation, git finds the worktree.
    func checkUsable() throws {
        guard let real = realpath(at(old).path, nil).map({ URL(fileURLWithPath: String(cString: $0)).lastPathComponent }) else {
            throw Wrong(description: "~/\(old) leads nowhere")
        }
        for folder in [old, oldest] {
            for (name, word) in [("sessions", "bravo"), ("groups", "the shop"), ("closed", "closed")] where text("\(folder)/\(name).json")?.contains(word) != true {
                throw Wrong(description: "~/\(folder)/\(name).json isn't what it was")
            }
        }
        for talk in Self.talks {
            let place = try conversation(talk, in: real)
            guard text("\(place)/talk-\(talk.id).jsonl") == "talk of \(talk.label)", text("\(place)/memory/MEMORY.md") == "memory of \(talk.label)" else {
                throw Wrong(description: "Claude Code doesn't find what @\(talk.label) said, under ~/\(real)")
            }
        }
        for folder in [real, old] {
            let changes = try git("status", "--porcelain", in: "\(folder)/worktrees/shop/alpha")
            guard changes == " M file.txt\n?? new.txt\n" else { throw Wrong(description: "git says \(changes.debugDescription) in ~/\(folder)") }
        }
        let trees = try git("worktree", "list", "--porcelain", in: "Code/shop")
        guard trees.contains("branch refs/heads/alpha"), !trees.contains("prunable") else { throw Wrong(description: "git has lost the worktree") }
    }

    func checkMoved(from before: [String: String], hasBoth: Bool) throws {
        try checkUsable()
        let after = try picture()
        guard after[newest]?.contains(FileAttributeType.typeDirectory.rawValue) == true else { throw Wrong(description: "~/\(newest) isn't the folder") }
        for folder in [old, oldest] where after[folder] != "link \(at(newest).path)" { throw Wrong(description: "~/\(folder) isn't a link to it") }
        // The number on the disk is in there: moved, not copied. A conversation's folder has another name now.
        func files(_ picture: [String: String]) -> Set<String> {
            Set(picture.filter { $0.value.hasPrefix(FileAttributeType.typeRegular.rawValue) }.map {
                let isTalk = $0.key.contains("/projects/"), isMemory = $0.key.hasSuffix("/memory/MEMORY.md")
                let place = isTalk ? URL(fileURLWithPath: $0.key).lastPathComponent : $0.key.replacingOccurrences(of: "\(old)/", with: "\(newest)/")
                    .replacingOccurrences(of: "Library/Caches/Tako", with: "Library/Caches/Sandtrout")
                    .replacingOccurrences(of: "Application Support/Tako", with: "Application Support/Sandtrout")
                // Of two memory files that are the same, one is left.
                return "\(place) \(isMemory ? text(of: $0.value) : $0.value)"
            })
        }
        let lost = files(before).subtracting(files(after)).sorted(), extra = files(after).subtracting(files(before)).sorted()
        guard lost.isEmpty, extra.isEmpty else { throw Wrong(description: "missing or changed: \(lost); not there before: \(extra)") }
        if hasBoth {
            for talk in Self.talks where talk.account == nil {
                guard text("\(try conversation(talk, in: newest))/talk-later.jsonl") == "later talk of \(talk.label)" else {
                    throw Wrong(description: "the later talk of @\(talk.label) is lost from view")
                }
            }
        }
        if let left = after.keys.first(where: { $0.contains("/projects/.") }) { throw Wrong(description: "left behind: \(left)") }
        guard migration(home).need() == .nothing else { throw Wrong(description: "it would move again") }
        // The next launch changes nothing.
        guard try move().end == "moved", try picture() == after else { throw Wrong(description: "the next launch changed something") }
    }

    private func text(of words: String) -> String { words.split(separator: " ", maxSplits: 3).last.map(String.init) ?? "" }

    // MARK: Every way it can end

    func move(_ how: String = "through", at index: Int = -1) throws -> Outcome {
        let (text, process) = try run(work.appendingPathComponent("rehearse").path, [how, home.path, "\(index)"],
                                      environment: ProcessInfo.processInfo.environment)
        return Outcome(lines: text.split(separator: "\n").map(String.init),
                       wasKilled: process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL)
    }

    /// The faults found, in words.
    func rehearse(hasBoth: Bool) -> [String] {
        var faults: [String] = []
        func attempt(_ name: String, _ body: ([String: String]) throws -> Void) {
            do {
                try build(hasBoth: hasBoth)
                try checkUsable()
                try body(try picture())
            } catch { faults.append("\(name): \(error)") }
        }
        var steps: [String] = []
        attempt("once through") { before in
            let done = try move()
            guard done.end == "moved" else { throw Wrong(description: done.end) }
            steps = done.steps
            try checkMoved(from: before, hasBoth: hasBoth)
        }
        guard !steps.isEmpty else { return faults + ["no step was seen, so nothing else was tried"] }
        for (index, step) in steps.enumerated() {
            attempt("killed at “\(step)”") { before in
                guard try move("kill", at: index).wasKilled else { throw Wrong(description: "it wasn't killed") }
                try checkUsable()
                let again = try move()
                guard again.end == "moved" else { throw Wrong(description: "the next launch: \(again.end)") }
                try checkMoved(from: before, hasBoth: hasBoth)
            }
            attempt("a failure at “\(step)”") { before in
                let failed = try move("fail", at: index)
                guard failed.end == "failed true asked to fail" else { throw Wrong(description: "it said: \(failed.end)") }
                try checkSame(before)
            }
        }
        var refused = 0
        for index in 0..<100 {
            var isPast = false
            attempt("exchange \(index + 1) refused") { before in
                let end = try move("refuse", at: index).end
                if end == "moved" { isPast = true; return }
                guard end.hasPrefix("failed true ") else { throw Wrong(description: "it said: \(end)") }
                refused += 1
                try checkSame(before)
            }
            if isPast { break }
        }
        if refused == 0 { faults.append("no exchange was refused") }
        print("  \(steps.count) steps, each killed and each failed; \(refused) exchanges, each refused; \(faults.count) faults")
        return faults
    }

    private func checkSame(_ before: [String: String]) throws {
        let after = try picture()
        let changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }.sorted()
        guard changed.isEmpty else { throw Wrong(description: "not put back: \(changed.prefix(5).joined(separator: ", "))") }
        try checkUsable()
    }
}

if arguments[1] != "all" {
    moveOnce(URL(fileURLWithPath: arguments[2], isDirectory: true), how: arguments[1], at: Int(arguments[3]) ?? -1)
    exit(0)
}
setvbuf(stdout, nil, _IONBF, 0)
var faults: [String] = []
for hasBoth in [false, true] {
    print(hasBoth ? "· a home with conversations under both names" : "· a home as the older app leaves it")
    faults += Rehearsal(git: arguments[3]).rehearse(hasBoth: hasBoth)
}
faults.forEach { print("FAULT \($0)") }
print(faults.isEmpty ? "All of it held." : "\(faults.count) faults.")
exit(faults.isEmpty ? 0 : 1)
// rebrand:keep-end
