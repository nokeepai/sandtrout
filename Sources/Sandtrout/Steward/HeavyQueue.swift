import Darwin
import Foundation

/// A counting semaphore for builds and test runs, leased by process: a slot frees when its
/// holder releases it or exits. Waiters are granted in arrival order. Lowering the capacity
/// never revokes a slot; it only holds back the next grant.
struct HeavyQueue {
    private(set) var limit: StewardRules.HeavyLimit
    var capacity: Int { max(1, limit.slots) }
    private(set) var holders: [pid_t] = []
    /// What each holder and waiter is running, for whoever waits behind it.
    private(set) var jobs: [pid_t: Job] = [:]
    private var waiters: [(pid: pid_t, grant: () -> Void)] = []

    struct Estimate: Equatable {
        let posted: Date
        let minutes: Int

        func remaining(at now: Date) -> String? {
            let elapsed = now.timeIntervalSince(posted)
            guard elapsed >= 0, elapsed < Double(minutes) * 60 else { return nil }
            return "about \(minutes - Int(elapsed / 60)) min left"
        }
    }

    struct Job: Equatable {
        /// The agent's label, when it runs in one of Sandtrout's terminals.
        var label: String?
        var command: String?
        /// When it began waiting, then when it got its slot.
        var since = Date()

        var session: UUID?
        var reference: UUID?
        var estimate: Estimate?

        var program: String {
            guard let word = command?.split(whereSeparator: \.isWhitespace).first else { return "Job" }
            let name = (String(word) as NSString).lastPathComponent
            guard name.first?.isLetter == true, name.count <= 24,
                  name.allSatisfy({ $0.isLetter || $0.isNumber || "-._+".contains($0) }) else { return "Job" }
            return name
        }

        func describe(now: Date) -> String {
            let who = [label.map { "@" + $0 }, command].compactMap { $0 }.joined(separator: " ")
            let hint = estimate?.remaining(at: now).map { ", maker estimates " + $0 } ?? ""
            return "\(who.isEmpty ? "another job" : who) (\(HeavyQueue.span(now.timeIntervalSince(since)))\(hint))"
        }
    }

    init(capacity: Int) { limit = .init(slots: capacity) }

    var waiting: Int { waiters.count }

    /// The Machine panel and the requesting agent see the same order. Keep command
    /// arguments, callbacks and process IDs out of the text that agents can read.
    struct Board: Equatable {
        struct Entry: Identifiable, Equatable {
            let id: pid_t
            let session: UUID?
            let label: String?
            let program: String
            let since: Date
            let position: Int?
            var reference: UUID?
            var estimate: Estimate?

            var status: String {
                guard let position else { return "Running" }
                return position == 1 ? "Next" : "#\(position)"
            }

            func age(_ now: Date) -> String { HeavyQueue.span(now.timeIntervalSince(since)) }
        }

        let capacity: Int
        let entries: [Entry]
        var reason: String? = nil
        var waiting: Int { entries.lazy.filter { $0.position != nil }.count }
        var running: Int { entries.count - waiting }
        var limit: String { "\(capacity) slot\(capacity == 1 ? "" : "s")" }

        var note: String {
            if let reason {
                let rest = running > capacity ? " Running jobs keep their place." : ""
                return "\(reason) The limit is \(limit).\(rest)"
            }
            if running > capacity {
                return "The current limit is \(limit). Running jobs keep their place while the Mac recovers."
            }
            if waiting > 0 {
                return "The Mac has \(limit). Times show how long each job has run or waited."
            }
            return "Up to \(limit) on this Mac. The limit adapts to memory, heat and disk space."
        }

        func update(for session: UUID, now: Date = Date()) -> String {
            let mine = entries.filter { $0.session == session }
            guard !mine.isEmpty else { return "" }
            let parts = mine.prefix(3).map { job in
                if let rank = job.position {
                    let place = rank == 1 ? "next" : "\(rank - 1) ahead"
                    return "waiting \(job.age(now)) (\(place))"
                }
                let time = job.estimate?.remaining(at: now).map { ", estimated " + $0 } ?? ""
                let ref = job.reference.map { " (job_ref \($0.uuidString))" } ?? ""
                return "running \(job.program) for \(job.age(now))\(time)\(ref)"
            }
            let more = mine.count > 3 ? ", +\(mine.count - 3) more" : ""
            var summary = " Your jobs are \(parts.joined(separator: ", "))\(more)."
            guard mine.contains(where: { $0.position != nil }) else { return summary }
            summary += " Queued jobs start automatically."
            let estimates = entries.filter { $0.position == nil && $0.session != session }
                .compactMap { $0.estimate?.remaining(at: now) }
            if !estimates.isEmpty {
                summary += " Other makers estimate \(estimates.prefix(4).joined(separator: ", ")) on their jobs."
            }
            return summary
        }
    }

    var board: Board {
        let ordered = holders + waiters.map(\.pid)
        let entries = ordered.enumerated().compactMap { (index, pid) -> Board.Entry? in
            guard let job = jobs[pid] else { return nil }
            let position = index < holders.count ? nil : index - holders.count + 1
            return Board.Entry(id: pid, session: job.session, label: job.label, program: job.program,
                               since: job.since, position: position, reference: job.reference, estimate: job.estimate)
        }
        return Board(capacity: capacity, entries: entries, reason: limit.reason)
    }

    /// One lease per pid: asking again while holding is granted at once, and asking again while
    /// waiting answers both asks on the one grant. A process whose ancestor holds a slot is part
    /// of that job (`ht heavy make` running `ht heavy cc`), so it's granted without another slot;
    /// waiting for one would deadlock the holder on its own child.
    mutating func acquire(_ pid: pid_t, ancestors: [pid_t] = [], job: Job = Job(), grant: @escaping () -> Void) {
        if holders.contains(pid) || !Set(ancestors).isDisjoint(with: holders) {
            grant()
            return
        }
        if let index = waiters.firstIndex(where: { $0.pid == pid }) {
            let earlier = waiters[index].grant
            waiters[index].grant = { earlier(); grant() }
            return
        }
        waiters.append((pid, grant))
        jobs[pid] = job
        pump()
    }

    /// Where a waiting `pid` stands: "2 ahead of you; running now: @api npm test (4 min)". Nil
    /// when it isn't waiting.
    func place(of pid: pid_t, now: Date = Date()) -> String? {
        guard let ahead = waiters.firstIndex(where: { $0.pid == pid }) else { return nil }
        let running = holders.map { (jobs[$0] ?? Job(since: now)).describe(now: now) }.joined(separator: ", ")
        let place = (ahead == 0 ? "you're next" : "\(ahead) ahead of you") + "; running now: " + running
        guard let reason = limit.reason else { return place }
        return place + ". " + reason + (limit.holdOverdue ? " Even overdue jobs wait for a slot." : "")
    }

    /// The reference belongs to this lease only. A reused pid or label cannot
    /// inherit an update, and an estimate never changes the queue or its limits.
    mutating func estimate(session: UUID, reference: UUID, minutes: Int, now: Date = Date()) -> Bool {
        guard (0...1440).contains(minutes), let pid = holders.first(where: {
            jobs[$0]?.session == session && jobs[$0]?.reference == reference
        }) else { return false }
        jobs[pid]?.estimate = minutes == 0 ? nil : Estimate(posted: now, minutes: minutes)
        return true
    }

    static func span(_ seconds: TimeInterval) -> String {
        seconds < 90 ? "\(max(0, Int(seconds))) s" : "\(Int(seconds / 60)) min"
    }

    /// Drops one lease (or a wait) held by `pid`.
    mutating func release(_ pid: pid_t) {
        if let index = holders.firstIndex(of: pid) {
            holders.remove(at: index)
        } else if let index = waiters.firstIndex(where: { $0.pid == pid }) {
            waiters.remove(at: index)
        }
        jobs[pid] = nil
        pump()
    }

    mutating func setLimit(_ limit: StewardRules.HeavyLimit) {
        self.limit = limit
        pump()
    }

    /// Frees the slots and waits of processes that are gone.
    mutating func reap(isAlive: (pid_t) -> Bool = HeavyQueue.isAlive) {
        holders.removeAll { !isAlive($0) }
        waiters.removeAll { !isAlive($0.pid) }
        let known = Set(holders).union(waiters.map(\.pid))
        jobs = jobs.filter { known.contains($0.key) }
        pump()
    }

    static func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// `pid`'s parent, grandparent, … up to (not including) launchd.
    static func ancestors(of pid: pid_t) -> [pid_t] {
        var chain: [pid_t] = []
        var current = pid
        for _ in 0..<64 {
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, current]
            guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == current else { break }
            let parent = info.kp_eproc.e_ppid
            guard parent > 1, parent != current else { break }
            chain.append(parent)
            current = parent
        }
        return chain
    }

    /// After its maximum wait ht asks whether to start anyway. If told to go, it
    /// execs in place. Count that process as running until it actually exits.
    mutating func startedAfterTimeout(_ pid: pid_t) {
        guard !limit.holdOverdue, let index = waiters.firstIndex(where: { $0.pid == pid }) else { return }
        grant(at: index)
    }

    private mutating func grant(at index: Int) {
        let next = waiters.remove(at: index)
        holders.append(next.pid)
        jobs[next.pid]?.since = Date()
        if jobs[next.pid]?.session != nil { jobs[next.pid]?.reference = UUID() }
        next.grant()
    }

    private mutating func pump() {
        while holders.count < capacity, !waiters.isEmpty { grant(at: 0) }
    }
}
