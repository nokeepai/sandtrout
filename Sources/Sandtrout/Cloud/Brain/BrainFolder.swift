import Foundation

/// Which folder on the server a new agent works in. The owner may still pick a project by its folder
/// on this Mac; the agent gets the same project on the server, copied from GitHub when it isn't there.
enum BrainFolder: Equatable, Sendable {
    /// Already a folder on the server.
    case server(String)
    /// The owner's home folder there.
    case home
    /// A GitHub project, and the folder inside it.
    case project(name: String, url: String, inside: String)
    /// Only on this Mac.
    case onlyHere

    /// Macs keep people under /Users, so a path under a Linux home or its shared folders is one of the
    /// server's, unless this Mac has it too. Asks Git, so call it off the main thread.
    static func of(_ folder: String) -> BrainFolder {
        let path = expandTilde(folder)
        let isHere = FileManager.default.fileExists(atPath: path)
        if !isHere, ["/home/", "/srv/", "/root/"].contains(where: path.hasPrefix) { return .server(path) }
        if path == NSHomeDirectory() { return .home }
        guard let root = GitInspector.query(path)?.mainRoot, let url = CloudTransport.origin(of: root).flatMap(CloudTransport.httpsCloneURL) else { return .onlyHere }
        return project(url: url, inside: path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : "")
    }

    static func project(url: String, inside: String) -> BrainFolder {
        let name = ((url as NSString).lastPathComponent as NSString).deletingPathExtension
        guard CloudTransport.isSafePathPart(name) else { return .onlyHere }
        // The folder of a worktree on this Mac means nothing there.
        return .project(name: name, url: url, inside: inside.hasPrefix(".claude/worktrees/") ? "" : inside)
    }

    /// What `script` reads. The names travel as data and never in the command.
    var names: [String: String]? {
        switch self {
        case .server(let path): return ["TAKO_FOLDER": path]
        case .home: return ["TAKO_FOLDER": ""]
        case .project(let name, let url, let inside): return ["TAKO_NAME": name, "TAKO_URL": url, "TAKO_INSIDE": inside]
        case .onlyHere: return nil
        }
    }

    /// Set beside `names`, a project that isn't there is not copied.
    static let onlyLook = "TAKO_LOOK"
    static let otherProjectCode = 45, noFolderCode = 46

    /// Prints the folder. A copy is made beside its place and moved there whole, so one that was cut
    /// off never looks like the project.
    static let script = #"""
    set -eu
    if [ -n "${TAKO_FOLDER+x}" ]; then
      cd "${TAKO_FOLDER:-$HOME}" 2>/dev/null || exit 46
      pwd -P; exit 0
    fi
    repo="$HOME/work/$TAKO_NAME"
    same() { printf '%s' "$1" | tr 'A-Z' 'a-z' | sed -E 's#/+$##; s#\.git$##; s#^.*[:/]([^/:]+/[^/:]+)$#\1#'; }
    if [ ! -e "$repo" ]; then
      [ -z "${TAKO_LOOK:-}" ] || exit 46
      mkdir -p "$HOME/work"
      new=$(mktemp -d "$repo.tako-copy.XXXXXX")
      trap 'rm -rf "$new"' EXIT
      GIT_TERMINAL_PROMPT=0 git clone -q -- "$TAKO_URL" "$new/copy" </dev/null >&2
      mv -T "$new/copy" "$repo" 2>/dev/null || [ -e "$repo/.git" ]
    fi
    [ "$(same "$(git -C "$repo" remote get-url origin 2>/dev/null || true)")" = "$(same "$TAKO_URL")" ] || exit 45
    cd "$repo/$TAKO_INSIDE" 2>/dev/null || cd "$repo"
    pwd -P
    """#

    /// The folder in what `script` printed, or why there is none.
    static func read(_ result: BoxCommandResult, name: String) -> Result<String, BrainStartRefusal> {
        let said = result.stdout.split(whereSeparator: \.isNewline).last.map(String.init)
        if result.succeeded, let said, said.hasPrefix("/") { return .success(said) }
        switch result.exitCode {
        case otherProjectCode: return .failure(.init("~/work/\(name) on your server is another project, so nothing was started."))
        case noFolderCode: return .failure(.init("\(name) isn't a folder on your server."))
        default:
            if result.timedOut { return .failure(.init("Copying \(name) to your server took too long.")) }
            let why = result.stderr.split(whereSeparator: \.isNewline).last.map { BoxText.printable(String($0)) } ?? "it gave no reason"
            return .failure(.init("\(name) couldn't be copied from GitHub to your server: \(String(why.prefix(200)))"))
        }
    }
}

/// Why no agent was started, in a sentence for the owner.
struct BrainStartRefusal: Error, Equatable {
    let why: String
    init(_ why: String) { self.why = why }
}
