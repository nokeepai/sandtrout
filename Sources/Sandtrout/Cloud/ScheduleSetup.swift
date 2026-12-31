import Foundation

/// A project the user has in Sandtrout on this Mac.
struct SandtroutProject: Equatable, Hashable, Sendable, Identifiable {
    /// What `tako-schedule copy` reads.
    struct Source: Encodable, Equatable, Sendable {
        let url: String
        let name: String
    }

    let root: String
    /// "owner/name" on GitHub, nil without such a remote.
    let github: String?

    var id: String { root }
    var name: String { (root as NSString).lastPathComponent }

    /// Built from the plain name, so a token in this Mac's remote address never leaves it.
    var source: Source? {
        guard let github, let repository = github.split(separator: "/").last.map(String.init) else { return nil }
        return Source(url: "https://github.com/\(github).git", name: Self.isFolderName(name) ? name : repository)
    }

    /// The host's own rule: letters, digits, dots, dashes and underscores, not starting with a dot or dash.
    static func isFolderName(_ name: String) -> Bool {
        name.range(of: "^[A-Za-z0-9_][A-Za-z0-9._-]{0,99}$", options: .regularExpression) != nil && !name.contains("\n")
    }

    /// The Git projects behind these folders, in the same order, worktrees under their main
    /// checkout. Asks Git, so not on the main thread.
    static func find(in folders: [String]) -> [SandtroutProject] {
        var seen = Set<String>()
        return folders.compactMap { GitInspector.query(expandTilde($0))?.mainRoot }.filter { seen.insert($0).inserted }.map { root in
            SandtroutProject(root: root, github: CloudTransport.origin(of: root).flatMap(CloudTransport.httpsCloneURL).flatMap(ProjectSize.repository))
        }
    }
}

/// What `tako-schedule setup` reports.
struct ScheduleSetup: Decodable, Equatable {
    struct Folder: Decodable, Equatable {
        let path: String
        var github: String? = nil

        var name: String { (path as NSString).lastPathComponent }
    }

    /// A word a newer scheduler may add reads as unknown.
    enum SignIn: String, Decodable {
        case ready, signedOut = "signed_out", notInstalled = "not_installed", unknown

        init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    enum FolderState: String, Decodable {
        case git, empty, plain, missing, unknown

        init(from decoder: Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    let folders: [Folder]
    let truncated: Bool
    var codex: SignIn? = nil
    var github: SignIn? = nil
    var folderState: FolderState? = nil
}

/// What Sandtrout knows about the jobs VM. Everything starts as unknown, which never stops a task.
struct ScheduleVM: Equatable {
    var folders: [ScheduleSetup.Folder] = []
    var truncated = false
    var codex = ScheduleSetup.SignIn.unknown
    var github = ScheduleSetup.SignIn.unknown
    var folderStates: [String: ScheduleSetup.FolderState] = [:]
    /// The scheduler there has no `setup` or `copy` yet.
    var isOutdated = false
    var mobile: ScheduleClient.MobileCheck?
    var mobileProblem: String?

    mutating func read(_ setup: ScheduleSetup, folder: String?) {
        (folders, truncated) = (setup.folders, setup.truncated)
        (codex, github) = (setup.codex ?? .unknown, setup.github ?? .unknown)
        if let folder, let state = setup.folderState { folderStates[folder] = state }
    }

    /// The older list: folders without their GitHub names, and the prepared mobile check.
    mutating func add(_ listed: ScheduleClient.Projects) {
        let known = Set(folders.map(\.path))
        folders += listed.folders.filter { !known.contains($0) }.map { .init(path: $0) }
        truncated = truncated || listed.truncated
        (mobile, mobileProblem) = (listed.mobile, listed.mobileProblem)
    }

    /// A later look at the same VM. One that got no answer changes nothing.
    mutating func refresh(from later: ScheduleVM) {
        if later.codex != .unknown { codex = later.codex }
        if later.github != .unknown { github = later.github }
        folderStates.merge(later.folderStates) { $1 }
    }

    /// Nil while nobody has asked. An older scheduler lists Git projects and can't say more.
    func state(of path: String) -> ScheduleSetup.FolderState? {
        if let known = folderStates[path] { return known }
        if folders.contains(where: { $0.path == path }) { return .git }
        return isOutdated ? .unknown : nil
    }

    func check(for path: String?) -> ScheduleClient.MobileCheck? {
        mobile.flatMap { $0.folder == path && $0.isValid ? $0 : nil }
    }

    enum Place: Equatable {
        case ready(String)
        case missing
        /// A folder of that name holds another project.
        case taken(String)
    }

    /// Where a project is on the VM: by its GitHub name, else by its folder name. Compared on this
    /// Mac, so the VM learns nothing about other projects.
    func place(of project: SandtroutProject) -> Place {
        if let github = project.github?.lowercased() {
            let same = folders.filter { $0.github?.lowercased() == github }
            if let found = same.first(where: { $0.name == project.name }) ?? same.first { return .ready(found.path) }
        }
        let names = Set([project.name, project.source?.name].compactMap { $0 })
        guard let named = folders.first(where: { names.contains($0.name) }) else { return .missing }
        // Both sides say where they come from, and it isn't the same place.
        return named.github != nil && project.github != nil ? .taken(named.path) : .ready(named.path)
    }
}

/// Something a task needs that the VM lacks, or that Sandtrout couldn't find out.
struct ScheduleNeed: Equatable, Identifiable {
    enum Level { case blocks, warns, unknown }

    let level: Level
    let text: String
    /// A line for the user's terminal that fixes it.
    var fix: String? = nil

    var id: String { text }

    static func all(for draft: ScheduleDraft, on vm: ScheduleVM) -> [ScheduleNeed] {
        guard !vm.isOutdated else {
            let old = ScheduleNeed(level: .unknown, text: "Sandtrout couldn’t check the sign-ins on the VM. "
                + ScheduleError.outdated("check them from Sandtrout").description)
            return [folder(draft, vm), old].compactMap { $0 }
        }
        return [folder(draft, vm), codex(draft, vm), github(draft, vm)].compactMap { $0 }
    }

    private static func folder(_ draft: ScheduleDraft, _ vm: ScheduleVM) -> ScheduleNeed? {
        let path = draft.cwd.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty, let state = vm.state(of: path) else { return nil }
        let name = draft.projectName ?? path
        switch state {
        case .missing: return .init(level: .blocks, text: "The VM has no folder named \(name). Choose another project.")
        case .plain where draft.mode == "goal":
            return .init(level: .blocks, text: "\(name) isn’t a Git project. A Goal tries changes on a copy made with Git, so choose a Git project or use Maker.")
        case .empty where draft.mode == "goal":
            return .init(level: .blocks, text: "\(name) has no commits yet. A Goal starts from the last commit, so make one first.")
        case .unknown where draft.mode == "goal":
            return .init(level: .unknown, text: "Sandtrout couldn’t find out whether \(name) is a Git project. A Goal needs one.")
        default: return nil
        }
    }

    private static func codex(_ draft: ScheduleDraft, _ vm: ScheduleVM) -> ScheduleNeed? {
        let runsCodex = draft.mode == "command" && draft.programName == "codex"
            && ["exec", "e"].contains(draft.argumentLines.split(whereSeparator: \.isNewline).first.map(String.init) ?? "")
        guard draft.mode != "command" || runsCodex else { return nil }
        switch vm.codex {
        case .ready: return nil
        case .signedOut:
            return .init(level: .blocks, text: "Codex isn’t signed in on the VM, so this task can’t run. Sign in from Terminal, then check again.",
                         fix: signIn("codex login --device-auth"))
        case .notInstalled:
            return .init(level: .blocks, text: "Codex isn’t installed on the VM, so this task can’t run. Run this in Sandtrout’s server kit folder, then check again.",
                         fix: bootstrap(""))
        case .unknown: return .init(level: .unknown, text: "Sandtrout couldn’t find out whether Codex is signed in on the VM.")
        }
    }

    /// Local work needs no GitHub, so only a task that runs `gh` is held back.
    private static func github(_ draft: ScheduleDraft, _ vm: ScheduleVM) -> ScheduleNeed? {
        let level: Level = draft.mode == "command" && draft.programName == "gh" ? .blocks : .warns
        let use = level == .blocks ? "so this task can’t run." : "so it can’t copy private projects or get new changes for them."
        switch vm.github {
        case .ready: return nil
        case .signedOut:
            return .init(level: level, text: "GitHub isn’t signed in on the VM, \(use) Sign in from Terminal, then check again.",
                         fix: signIn("gh auth login --hostname github.com --git-protocol https --web"))
        case .notInstalled:
            return .init(level: level, text: "GitHub isn’t signed in on the VM and its gh tool is missing, \(use) Run this in Sandtrout’s server kit folder, then check again.",
                         fix: bootstrap(" --with gh"))
        case .unknown: return .init(level: .unknown, text: "Sandtrout couldn’t find out whether GitHub is signed in on the VM.")
        }
    }

    private static func signIn(_ command: String) -> String {
        "\(ScheduleClient.terminalSSH()) -t \(ScheduleClient.host) 'bash -lc \"\(command)\"'"
    }

    private static func bootstrap(_ options: String) -> String {
        "\(ScheduleClient.terminalSSH()) \(ScheduleClient.host) 'bash -s -- --profile automation\(options)' < scripts/dedicated/tools/bootstrap.sh"
    }
}

extension ScheduleDraft {
    var programName: String { (program.trimmingCharacters(in: .whitespaces) as NSString).lastPathComponent }
}
