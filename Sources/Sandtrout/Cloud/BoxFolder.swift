import Foundation

/// Where a cloud agent's files are on its box: `/home/<user>/work/<project>/<its worktree>`. The
/// paths in `LaunchSpec` are this Mac's, which mean nothing to the agent, and what it reports
/// (files it edits, its folder) is never below them.
enum BoxFolder {
    /// Nil for an agent on this Mac, and when a name isn't one Sandtrout would use on a box.
    /// `root`: the project's checkout on this Mac, for a session with no plan at hand.
    static func path(for spec: LaunchSpec, plan: CloudSessionPlan? = nil, root: String? = nil, home: String = BoxStart.home) -> String? {
        guard spec.isCloud else { return nil }
        let checkout = plan?.projectRoot ?? root ?? expandTilde(spec.cwd)
        let project = plan?.projectName ?? (checkout as NSString).lastPathComponent
        let folder = CloudTransport.worktreeFolder(for: spec) ?? plan?.remoteDir ?? below(checkout, expandTilde(spec.cwd))
        let parts = [project] + folder.split(separator: "/").map(String.init)
        guard parts.allSatisfy(CloudTransport.isSafePathPart) else { return nil }
        return ([home, "work"] + parts).joined(separator: "/")
    }

    /// A box path as people and agents write it: `~/work/app`.
    static func short(_ path: String, home: String = BoxStart.home) -> String {
        path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    private static func below(_ root: String, _ folder: String) -> String {
        folder.hasPrefix(root + "/") ? String(folder.dropFirst(root.count + 1)) : ""
    }
}

extension TerminalSession {
    /// The agent's folder on its box, or nil for one on this Mac.
    var boxFolder: String? {
        let known = CloudSessions.active?.boxPlace(of: id)
        return BoxFolder.path(for: spec, plan: known?.plan, root: git?.mainRoot, home: known?.home ?? BoxStart.home)
    }

    /// The agent's folder as the agent itself names it, to compare with the paths in its requests.
    /// Without a box folder the Mac's stands in: then no path on the box counts as inside it.
    var folderInRequests: String { boxFolder ?? spec.workPath }
}
