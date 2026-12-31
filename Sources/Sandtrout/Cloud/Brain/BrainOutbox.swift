import Foundation

/// Messages the service hasn't confirmed yet, on disk, so that Sandtrout can quit while the connection is
/// down and still send them. Each keeps its request id: one that did arrive is not delivered twice.
struct BrainOutbox {
    struct Entry: Codable, Equatable {
        /// The request id.
        let id: String
        /// The service's memory it was meant for: names mean something else in another one.
        let epoch: String
        /// An agent's id, or "#group" or "@label" when `isAddress`.
        let to: String
        let isAddress: Bool
        let text: String
        let now: Bool
        var writer: String?

        init?(_ command: BrainCommand, epoch: String?) {
            guard let epoch else { return nil }
            (id, self.epoch) = (command.id, epoch)
            switch command.kind {
            case .message(let to, let text): (self.to, isAddress, self.text, now) = (to, true, text, false)
            case .messageAgent(let agent, let text, let now, let writer): (to, isAddress, self.text, self.now, self.writer) = (agent, false, text, now, writer)
            default: return nil
            }
        }

        var command: BrainCommand { BrainCommand(isAddress ? .message(to: to, text: text) : .messageAgent(to, text: text, now: now, writer: writer), id: id) }
    }

    /// Nil keeps them in memory only.
    var file: URL?
    private(set) var entries: [Entry] = []

    init(file: URL? = nil) {
        self.file = file
        guard let file, let data = try? Data(contentsOf: file) else { return }
        entries = (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    mutating func add(_ entry: Entry) {
        guard !entries.contains(where: { $0.id == entry.id }) else { return }
        entries.append(entry)
        save()
    }

    mutating func remove(_ id: String) {
        guard entries.contains(where: { $0.id == id }) else { return }
        entries.removeAll { $0.id == id }
        save()
    }

    /// Those meant for a memory the service no longer has.
    mutating func takeForeign(to epoch: String) -> [Entry] {
        let foreign = entries.filter { $0.epoch != epoch }
        guard !foreign.isEmpty else { return [] }
        entries.removeAll { $0.epoch != epoch }
        save()
        return foreign
    }

    /// For a new window: the service would take the same request from it for another one.
    mutating func takeAll() -> [Entry] {
        let all = entries
        entries = []
        save()
        return all
    }

    /// At once: Sandtrout may quit next. The file holds the owner's words, so only they can read it.
    private func save() {
        guard let file else { return }
        do {
            guard !entries.isEmpty else {
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
                return
            }
            try JSONEncoder().encode(entries).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            NSLog("Sandtrout: unsent messages couldn't be saved: \(error.localizedDescription)")
        }
    }
}
