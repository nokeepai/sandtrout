import AppKit

/// "Open in editor" for an agent on a server: its folder there, in Cursor or VS Code over ssh.
/// Both ask the owner's ssh for the way, so `~/.ssh/config` gets one line, once, after a yes.
@MainActor
enum ServerEditor {
    /// The editors that can, with their command and the scheme their links have.
    private static let tools = [
        "com.todesktop.230313mzl4w4u92": (command: "cursor", scheme: "cursor"),
        "com.microsoft.VSCode": (command: "code", scheme: "vscode"),
        "com.microsoft.VSCodeInsiders": (command: "code", scheme: "vscode-insiders"),
    ]

    static var installed: [Editors.Editor] { Editors.installed.filter { tools[$0.id] != nil } }

    /// Opens the agent's folder. False for an agent on this Mac, whose folder `Editors` opens.
    @discardableResult
    static func open(_ session: TerminalSession, in editor: Editors.Editor? = nil) -> Bool {
        guard session.spec.isCloud else { return false }
        guard let place = ServerPlace.of(session) else {
            ServerWords.report("The folder can't be opened now.", "\(session.label)'s server isn't connected.")
            return true
        }
        open(place.folder, place: place, in: editor)
        return true
    }

    static func open(_ folder: String, place: ServerPlace, in editor: Editors.Editor? = nil) {
        guard let editor = [editor].compactMap({ $0 }).first(where: { tools[$0.id] != nil }) ?? installed.first, let tool = tools[editor.id],
              let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: editor.id) else {
            return ServerWords.report("No editor for this folder.", "Folders on your server open in Cursor or VS Code. Install one of them.")
        }
        do {
            let endpoint = try place.endpoint()
            guard try prepare(endpoint, for: editor.name) else { return }
            try start(app, tool, host: alias(endpoint), folder: folder)
        } catch { ServerWords.report("\(editor.name) didn't open.", ServerWords.why(error)) }
    }

    private static func start(_ app: URL, _ tool: (command: String, scheme: String), host: String, folder: String) throws {
        guard let folderURI = address(scheme: "vscode-remote", host: "ssh-remote+" + host, path: folder),
              let link = address(scheme: tool.scheme, host: "vscode-remote", path: "/ssh-remote+\(host)" + folder) else { return }
        let command = app.appendingPathComponent("Contents/Resources/app/bin/\(tool.command)")
        guard FileManager.default.isExecutableFile(atPath: command.path) else {
            NSWorkspace.shared.open([link], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        let task = Process()
        task.executableURL = command
        task.arguments = ["--folder-uri", folderURI.absoluteString]
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
    }

    nonisolated static func address(scheme: String, host: String, path: String) -> URL? {
        // Letters that mean something in a link are part of the folder's name here.
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-~+")
        return path.addingPercentEncoding(withAllowedCharacters: plain).flatMap { URL(string: "\(scheme)://\(host)\($0)") }
    }

    // MARK: - The way there, for ssh

    /// The name `CloudTransport.sshConfig` gives the address in use.
    nonisolated static func alias(_ endpoint: BoxEndpoint) -> String { endpoint.host4 == nil ? endpoint.hostKeyAlias : endpoint.hostKeyAlias + "-4" }

    nonisolated private static var folder: URL { ControlPaths.supportDirectory.appendingPathComponent("editor-ssh") }
    nonisolated static var line: String { "Include \"\(folder.path)/*.config\"" }

    /// Whether ssh knows the server now; false when the owner said no.
    private static func prepare(_ endpoint: BoxEndpoint, for editor: String) throws -> Bool {
        try CloudSettings.makePrivateFolder(folder)
        try CloudTransport.sshConfig(for: endpoint)
            .write(to: folder.appendingPathComponent(endpoint.hostKeyAlias + ".config"), atomically: true, encoding: .utf8)
        // Often a link into a folder of settings: the file itself is written, the link stays.
        let config = URL(fileURLWithPath: expandTilde("~/.ssh/config")).resolvingSymlinksInPath()
        let text = FileManager.default.fileExists(atPath: config.path) ? try String(contentsOf: config, encoding: .utf8) : ""
        guard let changed = adding(line, to: text) else { return true }
        guard agrees(editor) else { return false }
        try save(changed, to: config)
        return true
    }

    private static func agrees(_ editor: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Let \(editor) reach your server?"
        alert.informativeText = "Sandtrout adds one line at the top of ~/.ssh/config, so ssh on this Mac knows your server. The rest of the file stays as it is.\n\n\(line)"
        alert.addButton(withTitle: "Add and open")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Nil when the line is there. At the top, as below a `Host` it would count for that one only.
    nonisolated static func adding(_ line: String, to text: String) -> String? {
        var isAtTop = true
        for each in text.split(separator: "\n") {
            let words = each.trimmingCharacters(in: .whitespaces)
            if words.lowercased().hasPrefix("host ") || words.lowercased().hasPrefix("match ") { isAtTop = false }
            if isAtTop, words == line { return nil }
        }
        return "# Sandtrout: the way to your server, for editors\n\(line)\n" + (text.isEmpty ? "" : "\n" + text)
    }

    nonisolated static func save(_ text: String, to config: URL) throws {
        let files = FileManager.default, folder = config.deletingLastPathComponent()
        if !files.fileExists(atPath: folder.path) {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let mode = (try? files.attributesOfItem(atPath: config.path))?[.posixPermissions] ?? 0o600
        try text.write(to: config, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: mode], ofItemAtPath: config.path)
    }
}
