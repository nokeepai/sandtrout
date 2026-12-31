import CryptoKit
import Foundation

/// Brings the team boards agents kept on this Mac (`.git/tako-board.json`) to the same projects on the
/// server, each once. The files are only read: they stay as they are, to go back to.
@MainActor
final class BoardImport {
    /// What it asks of the rest of Sandtrout and of the service.
    struct Links {
        /// The service's memory and connection. Nil: not connected, or it keeps no boards.
        var place: () -> Place?
        /// Folders of this Mac agents worked in.
        var folders: () -> [String]
        /// The main checkouts of these folders, without those that aren't there or in no repository.
        var roots: @Sendable ([String]) -> [String]
        /// The folder of the same project on the server. Nil: it has none. Copies nothing there.
        var find: @MainActor (_ root: String) async throws -> String?
        /// How many notes the project's board there has. Nil: no answer.
        var count: @MainActor (_ folder: String) async -> Int?
        /// True once the service took them.
        var send: @MainActor (_ folder: String, _ source: String, _ notes: [BrainJSON]) async -> Bool
        var tell: @MainActor (UserFacingError) -> Void
    }

    struct Place: Equatable {
        /// The service's memory. Another one has none of the boards.
        let epoch: String
        let connection: Int
        /// With a new project there, a board may have a place to go.
        let projects: Int
    }

    static let doneKey = "boardsOnServer", toldKey = "boardsToldAbout", macKey = "boardsMac"

    private let links: Links
    private let defaults: UserDefaults
    private var looked: Place?
    private(set) var running: Task<Void, Never>?

    init(_ links: Links, defaults: UserDefaults = .standard) { (self.links, self.defaults) = (links, defaults) }

    /// Called after every event, so it only looks once for each connection and new project.
    func serviceChanged() {
        guard running == nil, let place = links.place(), place != looked else { return }
        looked = place
        running = Task {
            await bring(place)
            running = nil
            // What changed meanwhile was passed over above.
            serviceChanged()
        }
    }

    private func bring(_ place: Place) async {
        let folders = links.folders(), roots = links.roots
        for root in await Task.detached(priority: .utility, operation: { roots(folders) }).value {
            guard links.place()?.epoch == place.epoch else { return }
            let source = source(root)
            guard done[source] != place.epoch else { continue }
            let name = (root as NSString).lastPathComponent
            switch await Task.detached(priority: .utility, operation: { OldBoard.read(root) }).value {
            case .none: continue
            case .unusable(let why):
                tellOnce(source, "file", .init(headline: "The old team board of \(name) wasn't brought to your server.", detail: why + " It stays on this Mac as it is."))
            case .notes(let board):
                guard let folder = try? await links.find(root), let known = await links.count(folder) else { continue }
                let notes = board.fitting(TeamBoard.noteCap - known)
                let missing = board.notes.count - notes.count
                guard !notes.isEmpty || board.notes.isEmpty else {
                    tellOnce(source, "full", Self.news(name, came: false, "\(Self.stay(missing)), because the board there is full."))
                    continue
                }
                if !notes.isEmpty { guard await links.send(folder, source, notes) else { continue } }
                done[source] = place.epoch
                EventLog.record("board", "brought \(notes.count) notes of \(name) to the server")
                let left = [missing > 0 ? "\(Self.stay(missing)), because the board there had no more room." : nil,
                            board.secrets > 0 ? "\(Self.stay(board.secrets)), because of what looks like a key or password." : nil].compactMap(\.self)
                if !left.isEmpty { tellOnce(source, "left", Self.news(name, came: !notes.isEmpty, left.joined(separator: " "))) }
            }
        }
    }

    private static func stay(_ count: Int) -> String { count == 1 ? "One note stays on this Mac only" : "\(count) notes stay on this Mac only" }

    private static func news(_ name: String, came: Bool, _ detail: String) -> UserFacingError {
        .init(headline: came ? "The old team board of \(name) is on your server now." : "The old team board of \(name) wasn't brought to your server.", detail: detail)
    }

    /// `about`: a file that was damaged and then repaired may still have something else to say.
    private func tellOnce(_ source: String, _ about: String, _ news: UserFacingError) {
        let told = defaults.stringArray(forKey: Self.toldKey) ?? [], key = about + " " + source
        guard !told.contains(key) else { return }
        defaults.set(told + [key], forKey: Self.toldKey)
        links.tell(news)
    }

    /// The memory of the service each source went to.
    private var done: [String: String] {
        get { defaults.dictionary(forKey: Self.doneKey) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: Self.doneKey) }
    }

    /// Always the same for a checkout on this Mac, and another one on another Mac. It says the
    /// project's name but not the path, which holds the user's.
    func source(_ root: String) -> String {
        let mac = defaults.string(forKey: Self.macKey) ?? UUID().uuidString
        defaults.set(mac, forKey: Self.macKey)
        let mark = SHA256.hash(data: Data((mac + "\n" + root).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "mac:\((root as NSString).lastPathComponent.prefix(80)):\(mark)"
    }
}

/// A board file of Sandtrout 0.2.0, ready for `board.import`.
struct OldBoard: Equatable, Sendable {
    enum Reading: Equatable, Sendable {
        case none
        case unusable(String)
        case notes(OldBoard)
    }

    /// Oldest first, as in the file.
    var notes: [BrainJSON] = []
    /// Left out because they seem to hold a key.
    var secrets = 0

    static let mostBytes = 4_000_000
    /// The service keeps this much of a note.
    static let longestNote = 1000
    /// All of them go in one line, and the service hangs up on one of a megabyte.
    static let mostSent = 600_000

    static func read(_ root: String) -> Reading {
        let git = (root as NSString).appendingPathComponent(".git"), file = (git as NSString).appendingPathComponent("tako-board.json")
        guard let facts = try? FileManager.default.attributesOfItem(atPath: file) else { return .none }
        // Reading a pipe or the like could wait forever.
        guard facts[.type] as? FileAttributeType == .typeRegular else { return .unusable("It isn't an ordinary file.") }
        guard let size = (facts[.size] as? NSNumber)?.intValue, size <= mostBytes else { return .unusable("The file is far larger than a board ever gets.") }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: file)) else { return .unusable("The file can't be read.") }
        let list = SavedListFile.read(data, as: BoardNote.self)
        guard !list.entries.isEmpty else { return list.damaged + list.unreadable.count > 0 ? .unusable("The file is damaged.") : .none }
        let clean = list.entries.filter { SecretScan.reason($0.text) == nil && SecretScan.reason($0.author) == nil }
        return .notes(OldBoard(notes: clean.map(json), secrets: list.entries.count - clean.count))
    }

    private static func json(_ note: BoardNote) -> BrainJSON {
        let text = note.text.unicodeScalars.count > longestNote ? String(String.UnicodeScalarView(note.text.unicodeScalars.prefix(longestNote - 1))) + "…" : note.text
        return .object(["author": .string(note.author), "text": .string(text), "date": .string(note.date.ISO8601Format())])
    }

    /// The newest that fit. A board that is full drops what came first, so more than there is room for
    /// would push out what agents wrote there since.
    func fitting(_ room: Int) -> [BrainJSON] {
        var bytes = 0
        let newest = notes.suffix(max(0, room)).reversed().prefix { note in
            bytes += ((try? JSONEncoder().encode(note).count) ?? Self.mostSent) + 1
            return bytes <= Self.mostSent
        }
        return newest.reversed()
    }
}

// MARK: - In Sandtrout

extension BoardImport {
    static let capability = "board"

    convenience init(_ service: BrainService, folders: @escaping () -> [String], tell: @escaping @MainActor (UserFacingError) -> Void) {
        self.init(Links(
            place: {
                guard service.session.isLive, service.session.capabilities.contains(Self.capability),
                      let epoch = service.session.state.epoch, let connection = service.connectionNumber else { return nil }
                return Place(epoch: epoch, connection: connection, projects: Set(service.session.state.agents.values.compactMap(\.project)).count)
            },
            folders: { folders() + service.naibFolders.keys },
            roots: { folders in
                let here = Set(folders.map { (expandTilde($0) as NSString).standardizingPath }).filter { FileManager.default.fileExists(atPath: $0) }
                return Set(here.compactMap { GitInspector.query($0)?.mainRoot }).sorted()
            },
            find: { root in try await Self.find(root, service) },
            count: { folder in
                guard case .gave(let json) = await service.read(.projectBoard(folder)) else { return nil }
                return json["notes"]?.list?.count
            },
            send: { folder, source, notes in
                let answer = await service.ask(.importBoard(project: folder, source: source, notes: notes))
                if case .refused(let why)? = answer { EventLog.record("board", "the server didn't take a board: \(BrainWords.clean(why))") }
                return answer == .done
            },
            tell: tell))
    }

    private static func find(_ root: String, _ service: BrainService) async throws -> String? {
        let place = await Task.detached(priority: .utility) { BrainFolder.of(root) }.value
        return try await BrainFolder.look(chosen: service.naibFolders[root], else: place, ask: service.doors.folder)
    }
}

extension BrainFolder {
    /// Where the owner said the project is when Naib moved, else the copy from the same place on GitHub.
    /// The first may be gone since, or have been on another server. The service takes a board for any
    /// path, so only a folder that is there counts.
    static func look(chosen: String?, else place: BrainFolder, ask: ([String: String]) async throws -> BoxCommandResult) async throws -> String? {
        if let chosen, !chosen.isEmpty, let names = BrainFolder.server(chosen).names {
            let result = try await ask(names)
            guard result.exitCode == noFolderCode else { return try? read(result, name: chosen).get() }
        }
        guard case .project(let name, _, _) = place, let names = place.names else { return nil }
        return try? read(try await ask(names.merging([onlyLook: "1"]) { $1 }), name: name).get()
    }
}
