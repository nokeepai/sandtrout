import Combine
import Foundation

/// The processor's time since it started, from one poll; two of them make a percentage.
struct BoxCPU: Equatable, Sendable {
    var busy: Int
    var total: Int
    var cores: Int

    func percent(since earlier: BoxCPU?) -> Double? {
        guard let earlier, total > earlier.total, busy >= earlier.busy else { return nil }
        return min(100, Double(busy - earlier.busy) / Double(total - earlier.total) * 100)
    }
}

struct BoxDisk: Equatable, Sendable {
    var totalMB: Int
    var freeMB: Int

    /// Below 5% or 10 GB, whichever is less, builds and git soon fail. Once short, it takes twice
    /// that to be well again, so the card doesn't blink.
    func isShort(was: Bool) -> Bool { freeMB < min(totalMB / 20, 10_240) * (was ? 2 : 1) }
}

/// The part of the poll that is about the server and not its agents.
enum BoxLoad {
    /// "cpu <busy> <total> <cores>" in 1/100 s, and "disk <total> <free>" in MB for the home folder.
    static let script = #"""
        awk '/^cpu / { for (i = 2; i <= 9; i++) t += $i; idle = $5 + $6 } /^cpu[0-9]/ { n++ } END { if (t) printf "cpu %.0f %.0f %d\n", t - idle, t, n }' "${TAKO_PROC_DIR:-/proc}/stat" 2>/dev/null
        df -Pk "$HOME" 2>/dev/null | awk 'NR == 2 { printf "disk %d %d\n", $2 / 1024, $4 / 1024 }'
        """#
}

/// What one agent's own processes hold in the server's memory.
struct ServerUse: Equatable, Identifiable, Sendable {
    /// The agent's, as the service knows it.
    let id: String
    let label: String
    let memoryMB: Int
}

/// The owner's server as the Servers page and the machine popover show it.
struct ServerStats: Equatable, Sendable {
    var cpuPercent: Double?
    var cores: Int?
    var memory: BoxMemory?
    var disk: BoxDisk?
    var agents = 0
    /// The largest first. Nil: only the service on the server can tell.
    var uses: [ServerUse]?
    /// Memory in use that is no agent's.
    var otherMB: Int?
    var at: Date?
    /// Why there is no news; nil while the link is up.
    var problem: String?

    /// `at` stays: old numbers are shown with their age, never as if they were current.
    func isFresh(now: Date) -> Bool { problem == nil && at.map { now.timeIntervalSince($0) < 60 } ?? false }

    /// "820 MB", "4.2 GB", "41 GB", "1.2 TB".
    static func size(_ megabytes: Int) -> String {
        let gigabytes = Double(max(0, megabytes)) / 1024
        if gigabytes < 0.95 { return "\(max(0, megabytes)) MB" }
        if gigabytes >= 1000 { return String(format: "%.1f TB", gigabytes / 1024) }
        return String(format: gigabytes < 9.95 ? "%.1f GB" : "%.0f GB", gigabytes)
    }
}

extension ServerStats {
    /// The service's answer to `server.load`, in bytes. Nil when it isn't one.
    /// `at` is this Mac's time: the two clocks needn't agree.
    init?(load: BrainJSON, at: Date = Date()) {
        func megabytes(_ json: BrainJSON?) -> Int? {
            json?.number.flatMap { (0...1e18).contains($0) ? Int($0 / 1_048_576) : nil }
        }
        guard let used = megabytes(load["memory_used"]), let memory = megabytes(load["memory_total"]), memory > 0, used <= memory,
              let diskUsed = megabytes(load["disk_used"]), let disk = megabytes(load["disk_total"]), disk > 0, diskUsed <= disk else { return nil }
        let uses = (load["agents"]?.list ?? []).prefix(200).compactMap { agent -> ServerUse? in
            guard let id = agent["agent"]?.text, let held = megabytes(agent["memory"]) else { return nil }
            return ServerUse(id: id, label: String((agent["label"]?.text ?? id).prefix(100)), memoryMB: held)
        }
        self.init(cpuPercent: load["processor_percent"]?.number.map { min(100, max(0, $0)) }, cores: load["processors"]?.whole,
                  memory: BoxMemory(totalMB: memory, availableMB: memory - used), disk: BoxDisk(totalMB: disk, freeMB: disk - diskUsed),
                  agents: uses.count, uses: uses.sorted { $0.memoryMB > $1.memoryMB }, otherMB: megabytes(load["everything_else"]), at: at)
    }
}

@MainActor
final class ServerMonitor: ObservableObject {
    static let shared = ServerMonitor()
    /// Nil until an agent's start has opened a link to the server in this run of Sandtrout.
    @Published private(set) var stats: ServerStats?
    private var lastCPU: BoxCPU?

    func note(_ snapshot: BoxSnapshot, now: Date = Date()) {
        let cpu = snapshot.cpu
        stats = ServerStats(cpuPercent: cpu?.percent(since: lastCPU), cores: cpu?.cores, memory: snapshot.memory, disk: snapshot.disk,
                            agents: snapshot.panes.filter { $0.key.hasPrefix("tako-") && $0.value.alive }.count, at: now)
        lastCPU = cpu
    }

    /// Nobody wants the link now, so that it is down is no problem. The numbers stay, with their age.
    func unwatched() {
        if stats?.problem != nil { stats?.problem = nil }
    }

    func lost(_ problem: String) {
        var next = stats ?? ServerStats()
        next.problem = problem
        if next != stats { stats = next }
    }
}
