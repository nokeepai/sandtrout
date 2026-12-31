import Foundation

/// Where a cloud agent's work stands, asked over the box's open link: one command on the connection
/// that is there anyway, one at a time per server (`ServerWorkWatch`).
enum BoxWorkFacts {
    /// A file list is a hint for the parent, not a transfer.
    static let mostFiles = 200

    /// `folder` is relative to the clone. Nil when a name could mean something to the shell.
    /// The Mac gives up on it after 15 seconds, but what it started would stay on the server: so every
    /// git command ends after four, and one that had to be ended is no answer, never a zero. Lines are
    /// left out when only they took too long. Paths are from the top of the checkout, as everybody's are.
    static func script(project: String, folder: String, base: String?) -> String? {
        let parts = [project] + folder.split(separator: "/").map(String.init)
        guard parts.allSatisfy({ CloudTransport.isSafePathPart($0) }) else { return nil }
        let base = base.flatMap { CloudTransport.isSafeRef($0) ? $0 : nil } ?? ""
        return #"""
        export GIT_TERMINAL_PROMPT=0 GIT_OPTIONAL_LOCKS=0
        limit=$(command -v timeout) && limit="$limit -k 1 4"
        g() { $limit git -c core.fsmonitor=false -c core.quotePath=false "$@" </dev/null 2>/dev/null; }
        cd "$HOME/work/\#(parts.joined(separator: "/"))" 2>/dev/null || exit 3
        top=$(g rev-parse --show-toplevel) && cd "$top" || exit 4
        branch=$(g rev-parse --abbrev-ref HEAD) || exit 4
        ahead=$(g rev-list --count HEAD --not --remotes) || exit 4
        dirty=$(g status --porcelain -- . ':(exclude).tako' ':(exclude).claude/worktrees') || exit 4
        echo "checkout $top"
        echo "branch $branch"
        echo "unpushed $ahead"
        echo "uncommitted $(printf '%s\n' "$dirty" | grep -c .)"
        b=''
        for r in 'origin/\#(base)' origin/HEAD; do
          b=$(g merge-base HEAD "$r") && [ -n "$b" ] && break
        done
        [ -n "$b" ] || exit 0
        lines=1
        d=$(g diff --no-ext-diff --no-textconv --no-renames --numstat "$b" --) || {
          lines=''
          d=$(g diff --no-renames --name-only "$b" --) || exit 0
          d=$(printf '%s\n' "$d" | awk 'length { print "0\t0\t" $0 }')
        }
        new=$(g ls-files --others --exclude-standard -- . ':(exclude).tako' ':(exclude).claude/worktrees') || exit 0
        more=$(printf '%s\n' "$new" | head -n \#(NewFileLines.maxFiles) | while IFS= read -r f; do
          [ -f "$f" ] && [ ! -L "$f" ] && [ "$(wc -c <"$f")" -le 262144 ] && awk 'END { print NR }' <"$f"
        done | awk '{ n += $1 } END { print n + 0 }')
        { printf '%s\n' "$d"; printf '%s\n' "$new" | awk 'length { print "0\t0\t" $0 }'; } | LC_ALL=C sort -t "$(printf '\t')" -k3 | awk -F '\t' -v more="$more" -v lines="$lines" '
          $3 == "" { next }
          { added += $1; removed += $2 }
          !($3 in seen) { seen[$3]; if (++n <= \#(mostFiles)) print "file " $3 }
          END { print "files " n + 0; if (lines) print "lines " added + more, removed + 0 }'
        """#
    }

    /// A box may answer anything: what isn't understood is left out, and names become plain text.
    static func parse(_ output: String) -> WorkFacts? {
        var facts = WorkFacts(isOnBox: true)
        var files: [String] = []
        for line in output.split(separator: "\n") {
            guard let space = line.firstIndex(of: " ") else { continue }
            let value = String(BoxText.printable(String(line[line.index(after: space)...])).prefix(300))
            switch line[..<space] {
            case "checkout" where !value.isEmpty: facts.checkout = value
            case "branch" where !value.isEmpty: facts.branch = value == "HEAD" ? nil : value
            case "unpushed": facts.unpushed = Int(value).flatMap { $0 >= 0 ? $0 : nil }
            case "uncommitted": facts.uncommitted = Int(value).flatMap { $0 >= 0 ? $0 : nil }
            case "file" where files.count < mostFiles: files.append(value)
            case "files":
                facts.files = files
                facts.fileCount = Int(value).map { max($0, files.count) }
            case "lines":
                let counts = value.split(separator: " ").compactMap { Int($0) }.filter { $0 >= 0 }
                if counts.count == 2 { (facts.added, facts.removed) = (counts[0], counts[1]) }
            default: continue
            }
        }
        return facts.unpushed == nil ? nil : facts
    }
}
