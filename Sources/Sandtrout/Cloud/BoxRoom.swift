import Foundation

/// A box's memory, from the poll.
struct BoxMemory: Equatable, Sendable {
    var totalMB: Int
    var availableMB: Int

    /// Runs on the box after the rest of the poll (`BoxSnapshot.script`).
    static let script = #"""
        awk '$1 == "MemTotal:" { t = $2 } $1 == "MemAvailable:" { a = $2 } END { if (t) print "mem", int(t / 1024), int(a / 1024) }' "${TAKO_PROC_DIR:-/proc}/meminfo" 2>/dev/null
        """#

    /// "mem <total> <available>", as split by the poll's parser.
    init?(_ fields: [String]) {
        guard fields.count == 3, let total = Int(fields[1]), let available = Int(fields[2]), total > 0, available >= 0 else { return nil }
        self.init(totalMB: total, availableMB: available)
    }

    init(totalMB: Int, availableMB: Int) {
        (self.totalMB, self.availableMB) = (totalMB, availableMB)
    }

    /// Below a twelfth (680 MB of 8 GB) Linux soon ends the biggest program, which is an agent.
    /// Once short, it takes twice that to be well again, so the card doesn't blink.
    func isShort(was: Bool) -> Bool { availableMB < totalMB / (was ? 6 : 12) }
}

/// Says that a box is too small for its agents. Sandtrout never picks a bigger one by itself.
enum BoxRoom {
    static func card(_ memory: BoxMemory, agents: Int, isMetered: Bool = CloudStart.isMetered) -> String {
        "\(isMetered ? "Box" : "Cloud server") low on memory: \(numbers(memory)), \(count(agents))"
    }

    static func advice(_ memory: BoxMemory, agents: Int, size: BoxSize?, isMetered: Bool = CloudStart.isMetered) -> String {
        // The user's own server has no size to pick.
        guard isMetered else {
            return "Your cloud server is low on memory: \(numbers(memory)) with \(count(agents)) on it. Linux may end one of them. Close a maker."
        }
        let bigger = (size ?? .standard).next.map { size in
            ", or pick a \(size.name) box (\(size.facts)) in the Run menu, which counts from its next start"
        } ?? ""
        return "This project's box is low on memory: \(numbers(memory)) with \(count(agents)) on it. Linux may end one of them. Close a maker\(bigger)."
    }

    static func card(_ disk: BoxDisk) -> String { "Server disk nearly full: \(room(disk))" }

    static func advice(_ disk: BoxDisk) -> String {
        "Your server's disk is nearly full: \(room(disk)). Builds and commits there will soon fail. Remove worktrees and build output nobody needs."
    }

    private static func room(_ disk: BoxDisk) -> String {
        String(format: "%.1f of %.0f GB free", Double(disk.freeMB) / 1024, Double(disk.totalMB) / 1024)
    }

    private static func numbers(_ memory: BoxMemory) -> String {
        String(format: "%.1f of %.1f GB free", Double(memory.availableMB) / 1024, Double(memory.totalMB) / 1024)
    }

    private static func count(_ agents: Int) -> String { "\(agents) maker\(agents == 1 ? "" : "s")" }
}
