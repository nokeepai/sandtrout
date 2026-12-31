import Foundation

/// Which sshd process on the server carries this Sandtrout's tunnel, written down there by the tunnel
/// itself. After a lost network that process can go on holding the bridge's port. The server's
/// agents have no sudo, so nobody there can look up who holds a port; Sandtrout may only end the process
/// it recorded, and only while that is provably the same one.
enum TunnelRecord {
    /// This Sandtrout home on this Mac. Two Macs can have the same user name and so the same path, and
    /// neither may end the other's tunnel: hence a random name, not a hash of the path.
    static func owner(in directory: URL = CloudSessions.directory) -> String? {
        let file = directory.appendingPathComponent("link-owner")
        if let kept = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), isOwner(kept) { return kept }
        let fresh = (0..<8).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
        do {
            try CloudSettings.makePrivateFolder(directory)
            try fresh.write(to: file, atomically: true, encoding: .utf8)
            return fresh
        } catch { return nil }
    }

    static func isOwner(_ text: String) -> Bool { text.range(of: "^[0-9a-f]{16}$", options: .regularExpression) != nil }

    /// `started <pid>`: when it began, in the kernel's own count. Its name can hold spaces, so what
    /// follows the last ")" is read. `is_sshd <pid>`: a process of that name.
    private static let helpers = #"""
        proc="${TAKO_PROC_DIR:-/proc}"
        started() { sed 's/^.*) //' "$proc/$1/stat" 2>/dev/null | cut -d' ' -f20; }
        is_sshd() { case "$(cat "$proc/$1/comm" 2>/dev/null)" in sshd*) ;; *) return 1 ;; esac; }
        boot=$(cat "$proc/sys/kernel/random/boot_id" 2>/dev/null)
        """#

    /// Run over the tunnel's own connection: its sshd is the parent of the shell that runs this.
    static func save(owner: String) -> String {
        helpers + "\n" + #"""
        is_sshd "$PPID" && s=$(started "$PPID") && [ -n "$s" ] && [ -n "$boot" ] || exit 0
        umask 077
        mkdir -p "$HOME/.tako/links" && printf '%s %s %s\n' "$PPID" "$s" "$boot" > "$HOME/.tako/links/\#(owner)"
        """#
    }

    /// Ends the recorded process if it still is that one, and prints "freed"; otherwise "unknown".
    static func free(owner: String) -> String {
        helpers + "\n" + #"""
        f="$HOME/.tako/links/\#(owner)"
        p=""; s=""; b=""
        [ -f "$f" ] && read -r p s b < "$f"
        rm -f "$f"
        case "$p" in ''|*[!0-9]*|0|1) echo unknown; exit 0 ;; esac
        if [ -n "$b" ] && [ "$b" = "$boot" ] && [ -n "$s" ] && [ "$(started "$p")" = "$s" ] && is_sshd "$p" && kill "$p" 2>/dev/null; then
          echo freed
        else
          echo unknown
        fi
        """#
    }
}
