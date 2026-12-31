import Foundation

/// Deletes files in ~/.sandtrout that Sandtrout made for a moment and nothing reads any more: images pasted
/// into messages, and the per-launch configs and answers `ht mcp-lazy` keeps for the user's MCP
/// servers. Only files with the names Sandtrout gives them, and only long after their last use. Runs at
/// launch and once a day, on `WorktreeJanitor.queue`.
///
/// Folders of removed accounts stay: they hold a sign-in and its history (`AccountStore.remove`).
enum SupportJanitor {
    /// A conversation can still be opened by its id once Sandtrout has forgotten its session.
    static let attachmentsKeptFor: TimeInterval = 90 * 24 * 3600
    /// Written again at each launch of an agent that uses it.
    static let configsKeptFor: TimeInterval = 30 * 24 * 3600
    /// Written again whenever its server starts. Without it the server starts with the agent, once.
    static let answersKeptFor: TimeInterval = 90 * 24 * 3600

    static let attachmentName = "image-[0-9A-F]{8}\\.png"
    private static let configName = "claude-[0-9a-f]{16}\\.json"
    private static let answersName = "[0-9a-f]{64}\\.json"

    /// A session that is open or can be reopened, and where its conversation is kept.
    struct Conversation {
        var since: Date
        /// Nil when it can't be found or isn't on this Mac.
        var file: () -> URL?
    }

    struct File: Equatable {
        var name: String
        var changed: Date
    }

    /// The files of `folder` named like `pattern` that nobody changed for `keepFor`.
    static func old(in folder: URL, named pattern: String, keepFor: TimeInterval, now: Date) -> [File] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []
        return files.compactMap { url in
            guard url.lastPathComponent.range(of: "^\(pattern)$", options: .regularExpression) != nil,
                  let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let changed = values.contentModificationDate, now.timeIntervalSince(changed) >= keepFor else { return nil }
            return File(name: url.lastPathComponent, changed: changed)
        }
    }

    /// Attachments no conversation names. One whose text can't be read may name any image saved
    /// since it began, or shortly before: a message is written before its agent starts.
    static func unused(_ attachments: [File], named: Set<String>, unreadableSince: Date?) -> [File] {
        attachments.filter { file in
            !named.contains(file.name) && unreadableSince.map { file.changed < $0.addingTimeInterval(-24 * 3600) } ?? true
        }
    }

    /// Blocks; run it off the main thread. `running` gives every process's command line, nil when
    /// they can't be listed.
    static func collect(in support: URL, conversations: [Conversation], now: Date = Date(),
                        running: () -> String? = { runProcess("/bin/ps", ["-axww", "-o", "args="], timeout: 15) },
                        log: (String) -> Void = { EventLog.record("gc", $0) }) {
        func remove(_ files: [File], from folder: URL, _ what: String) {
            let gone = files.filter { (try? FileManager.default.removeItem(at: folder.appendingPathComponent($0.name))) != nil }
            if !gone.isEmpty { log("removed \(gone.count) \(what) from \(abbreviateHome(folder.path))") }
        }

        let attachments = support.appendingPathComponent("attachments", isDirectory: true)
        let images = old(in: attachments, named: attachmentName, keepFor: attachmentsKeptFor, now: now)
        if !images.isEmpty {
            var texts = savedTexts(in: support), unreadableSince: Date?
            for conversation in conversations {
                if let file = conversation.file() { texts.append(file) }
                else { unreadableSince = min(unreadableSince ?? conversation.since, conversation.since) }
            }
            if let named = attachmentsNamed(in: texts) {
                remove(unused(images, named: named, unreadableSince: unreadableSince), from: attachments, "old attachments")
            }
        }

        let configs = support.appendingPathComponent("mcp-lazy", isDirectory: true)
        let written = old(in: configs, named: configName, keepFor: configsKeptFor, now: now)
        // An agent up for weeks still has its config on its command line.
        if !written.isEmpty, let running = running() {
            remove(written.filter { !running.contains($0.name) }, from: configs, "old MCP configs")
        }

        let answers = support.appendingPathComponent("mcp-cache", isDirectory: true)
        remove(old(in: answers, named: answersName, keepFor: answersKeptFor, now: now), from: answers, "old MCP server caches")
    }

    /// Sandtrout's own notes: saved sessions, unsent and queued messages, Naib's notes, long tasks.
    private static func savedTexts(in support: URL) -> [URL] {
        [support, support.appendingPathComponent("messages")].flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { ["json", "md"].contains($0.pathExtension) }
        }
    }

    /// Every attachment `files` name; nil when one of them couldn't be read. By name alone: JSON may
    /// write a path's slashes escaped. Transcripts run to hundreds of megabytes, so grep reads them.
    static func attachmentsNamed(in files: [URL]) -> Set<String>? {
        guard !files.isEmpty else { return [] }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/grep")
        process.arguments = ["-aohE", attachmentName, "--"] + files.map(\.path)
        process.environment = ["LC_ALL": "C"]
        // 1 is no match; anything else but 0 is a file it couldn't read.
        guard let result = try? ChildProcess.run(process, timeout: 300), !result.timedOut, !result.wroteTooMuch,
              result.exitCode == 0 || result.exitCode == 1 else { return nil }
        return Set(String(decoding: result.output, as: UTF8.self).split(separator: "\n").map(String.init))
    }
}
