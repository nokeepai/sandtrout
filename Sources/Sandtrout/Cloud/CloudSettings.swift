import CryptoKit
import Darwin
import Foundation

/// Where a new agent runs when nobody says, and what decided it.
struct AgentPlace: Equatable, Sendable {
    enum Why: Sendable {
        /// The project's own setting.
        case project
        /// The user's default for all projects.
        case standard
        /// The default is the server, and none is set up.
        case notReady
        /// The default is the server, and this folder isn't a project it can clone.
        case cannotGo
        /// `TAKO_CLOUD=1`.
        case forced
    }

    var isCloud: Bool
    var why: Why
}

/// Where new agents run, and the cloud knobs. This Mac, until the user makes their server the
/// default (Settings) or switches a project (the Run menu); a project's own choice comes before the
/// default, and `TAKO_CLOUD=1` before both.
enum CloudSettings {
    static let projectsKey = "dedicatedProjects"
    /// Projects the user keeps on this Mac whatever the default is.
    static let macProjectsKey = "dedicatedMacProjects"
    static let defaultKey = "dedicatedIsDefault"
    static let idleKey = "cloudIdleMinutes"
    static let githubKey = "dedicatedGitHubSignIn"
    static let dailyKey = "cloudDailyDollars"
    static let silentKey = "cloudSilentMinutes"
    static let setupKey = "dedicatedAgentSetup"
    static let setupTitle = "Send my maker setup to my VM"
    static let envTitle = "Env files for cloud makers…"
    static let githubTitle = "Let cloud makers use my GitHub sign-in"
    static let githubWarning = "Sends this Mac's gh sign-in to your personal VM to clone private repositories and push. Any code running on that VM can use it"
    /// Whether Claude on boxes can run on a `claude setup-token` token kept on this Mac. Off:
    /// Claude signs in once on each box, with its own sign-in. The screens and texts follow this.
    static let usesClaudeToken = false
    /// Ends every message about something cloud is missing.
    static let setupHint = "Set it up in Settings › Your server"

    static var forced: Bool { ProcessInfo.processInfo.environment["TAKO_CLOUD"] == "1" }
    /// `TAKO_CLOUD_TRANSPORT=ssh` skips mosh, for networks that drop UDP.
    static var sshOnly: Bool { ProcessInfo.processInfo.environment["TAKO_CLOUD_TRANSPORT"] == "ssh" }

    static var cloudRoots: Set<String> { Set(UserDefaults.standard.stringArray(forKey: projectsKey) ?? []) }
    static var macRoots: Set<String> { Set(UserDefaults.standard.stringArray(forKey: macProjectsKey) ?? []) }

    /// "New agents run on: your server". Off until the user picks it, also where a server is set up:
    /// an upgrade must not start sending projects there that ran on this Mac.
    static var prefersServer: Bool {
        get { UserDefaults.standard.bool(forKey: defaultKey) }
        set { UserDefaults.standard.set(newValue, forKey: defaultKey) }
    }

    /// The default as it works out: without a server it is this Mac.
    static var defaultsToServer: Bool { prefersServer && CloudStart.hasKey() }

    /// Cheap check before any git work: with nothing on Cloud, launches stay on the old path.
    static var anyCloud: Bool { forced || !cloudRoots.isEmpty || defaultsToServer }

    static func isCloud(projectRoot: String) -> Bool { (choice(at: projectRoot) ?? standard(projectRoot)).isCloud }

    /// Whether a new agent in `folder` runs in the cloud when nobody says. Asks Git, so call it off
    /// the main thread.
    static func isCloud(folder: String) -> Bool { place(folder: folder).isCloud }

    /// Where a new agent in `folder` runs, and why. When Git can't name the project, a folder inside
    /// a cloud project still counts as one: a mistake here must not start the agent on this Mac.
    static func place(folder: String) -> AgentPlace {
        if forced { return AgentPlace(isCloud: true, why: .forced) }
        let (cloud, mac) = (cloudRoots, macRoots)
        guard !cloud.isEmpty || !mac.isEmpty || prefersServer else { return AgentPlace(isCloud: false, why: .standard) }
        let path = expandTilde(folder), root = GitInspector.query(path)?.mainRoot
        if let choice = root.flatMap(choice(at:)) { return choice }
        let resolved = CloudTransport.realPath(path)
        let around = cloud.union(mac).filter { root in [path, resolved].contains { $0 == root || $0.hasPrefix(root + "/") } }
        // The nearest one counts.
        if let choice = around.max(by: { $0.count < $1.count }).flatMap(choice(at:)) { return choice }
        return standard(root)
    }

    /// The user's own choice for the project at `root`.
    private static func choice(at root: String) -> AgentPlace? {
        if forced { return AgentPlace(isCloud: true, why: .forced) }
        if cloudRoots.contains(root) { return AgentPlace(isCloud: true, why: .project) }
        return macRoots.contains(root) ? AgentPlace(isCloud: false, why: .project) : nil
    }

    /// The default, for a project without a choice of its own; `root` is nil for a folder that is none.
    private static func standard(_ root: String?) -> AgentPlace {
        guard prefersServer else { return AgentPlace(isCloud: false, why: .standard) }
        guard CloudStart.hasKey() else { return AgentPlace(isCloud: false, why: .notReady) }
        // Nobody chose the server for this folder, so one it can't take starts here, not nowhere.
        guard let root, CloudTransport.isSafePathPart((root as NSString).lastPathComponent),
              CloudTransport.origin(of: root).flatMap(CloudTransport.httpsCloneURL) != nil else { return AgentPlace(isCloud: false, why: .cannotGo) }
        return AgentPlace(isCloud: true, why: .standard)
    }

    /// Whether boxes get this Mac's `gh` sign-in (to clone private repositories and push). Off
    /// until the user turns it on: any code running on a box can read it.
    static var sharesGitHub: Bool {
        get { UserDefaults.standard.bool(forKey: githubKey) }
        set { UserDefaults.standard.set(newValue, forKey: githubKey) }
    }

    /// Whether boxes get the user's own CLAUDE.md, skills and the like (AgentSetup). On until
    /// turned off: it holds instructions, not secrets, and the pane says so the first time.
    static var sendsSetup: Bool {
        get { UserDefaults.standard.object(forKey: setupKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: setupKey) }
    }

    /// The project's own place, which the default doesn't change.
    static func setCloud(_ on: Bool, projectRoot: String) {
        save(on ? cloudRoots.union([projectRoot]) : cloudRoots.subtracting([projectRoot]), projectsKey)
        save(on ? macRoots.subtracting([projectRoot]) : macRoots.union([projectRoot]), macProjectsKey)
    }

    /// Forgets the project's own place.
    static func useDefault(projectRoot: String) {
        save(cloudRoots.subtracting([projectRoot]), projectsKey)
        save(macRoots.subtracting([projectRoot]), macProjectsKey)
    }

    private static func save(_ roots: Set<String>, _ key: String) { UserDefaults.standard.set(roots.sorted(), forKey: key) }

    struct ProjectChoice: Identifiable, Equatable {
        var root: String
        var isCloud: Bool
        var id: String { root }
    }

    /// The projects with a place of their own, by path.
    static var projectChoices: [ProjectChoice] {
        let cloud = cloudRoots
        return cloud.union(macRoots).sorted().map { ProjectChoice(root: $0, isCloud: cloud.contains($0)) }
    }

    /// Minutes with no agent activity before Sandtrout stops a project's box.
    static var idleMinutes: Int {
        get {
            let value = UserDefaults.standard.integer(forKey: idleKey)
            return value > 0 ? value : 20
        }
        set { UserDefaults.standard.set(newValue, forKey: idleKey) }
    }

    /// Minutes an agent may claim to work while nothing on its box moves, before Sandtrout stops it.
    static var silentMinutes: Int {
        let value = UserDefaults.standard.integer(forKey: silentKey)
        return value > 0 ? value : 60
    }

    /// Most dollars Sandtrout's boxes may cost in one day on this Mac: about 27 hours of one box.
    static var dailyDollars: Double {
        get {
            let value = UserDefaults.standard.double(forKey: dailyKey)
            return value > 0 ? value : 1
        }
        set { UserDefaults.standard.set(newValue, forKey: dailyKey) }
    }

    static let raiseLimitHint = "You can raise it in Settings › Your server."

    /// Names this Mac and Sandtrout home in box labels: two Macs, or a dev build beside the app, never
    /// touch each other's boxes. A hash, so the provider learns nothing about the machine from it.
    static let macID: String = {
        var uuid = [UInt8](repeating: 0, count: 16)
        var wait = timespec(tv_sec: 5, tv_nsec: 0)
        // Fails only on a machine without one; the home folder then tells Macs apart on its own.
        _ = gethostuuid(&uuid, &wait)
        let digest = SHA256.hash(data: Data(uuid) + Data(LegacyNames.identityPath().utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }()

    /// `cloud/` holds task text and box addresses: for this user only.
    static func makePrivateFolder(_ url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if (try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) != 0o700 {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
    }

    static func dollars(_ value: Double) -> String { String(format: "$%.2f", value) }
}
