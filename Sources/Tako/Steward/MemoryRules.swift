import Foundation

/// One look at the Mac's memory: how hard the kernel squeezes, and what is still to be had.
struct MemoryReading: Equatable, Sendable {
    var pressure: MemoryPressure
    var available: UInt64
    var total: UInt64

    static func now() -> MemoryReading {
        MemoryReading(pressure: .current(), available: HostMemory.availableBytes(), total: HostMemory.totalBytes)
    }

    /// Zero is what a failed read gives, which says nothing about memory.
    func isBelow(_ fraction: Double) -> Bool {
        total > 0 && available > 0 && Double(available) < Double(total) * fraction
    }
}

/// How short memory is, from the kernel's level and from headroom as a share of the RAM installed.
/// It rises at once and falls only after `calm`, and headroom has to pass a higher line to fall
/// than to rise, so hovering at a line doesn't flap.
struct MemoryGauge {
    static let shortBelow = 0.08, shortUntil = 0.12
    static let criticalBelow = 0.04, criticalUntil = 0.06
    static let calm: TimeInterval = 20
    /// Seconds between looks: often while memory is short, rarely otherwise (the kernel's own
    /// warning is an event, which is looked at right away).
    static let shortInterval: TimeInterval = 3, idleInterval: TimeInterval = 30

    /// What launches and heavy jobs go by.
    private(set) var level = MemoryPressure.normal
    /// The last reading by itself, without the wait for calm: whether more has to be freed.
    private(set) var current = MemoryPressure.normal
    private var easedAt: Date?

    var interval: TimeInterval { level == .normal ? Self.idleInterval : Self.shortInterval }

    /// Returns whether `level` changed.
    mutating func update(_ reading: MemoryReading, now: Date) -> Bool {
        current = judge(reading)
        guard current < level else {
            easedAt = nil
            defer { level = current }
            return level != current
        }
        let since = easedAt ?? now
        easedAt = since
        guard now.timeIntervalSince(since) >= Self.calm else { return false }
        easedAt = nil
        level = current
        return true
    }

    /// Low headroom alone is never critical: macOS keeps "free" low on purpose, so that takes the
    /// kernel's word too.
    private func judge(_ reading: MemoryReading) -> MemoryPressure {
        switch reading.pressure {
        case .critical: return .critical
        case .warning: return reading.isBelow(level == .critical ? Self.criticalUntil : Self.criticalBelow) ? .critical : .warning
        case .normal: return reading.isBelow(level == .normal ? Self.shortBelow : Self.shortUntil) ? .warning : .normal
        }
    }
}

/// Which idle agent sleeps next while memory is short: the largest, and only once the one before
/// it has let go of its memory and the Mac has had a moment to show it.
struct PressureSleeper {
    struct Candidate: Equatable {
        var id: UUID
        var footprint: UInt64
        /// How long it has been idle and not looked at.
        var quietFor: TimeInterval
    }

    struct Outcome: Equatable {
        var id: UUID
        var freed: UInt64
    }

    static let quiet: TimeInterval = 5 * 60, quietWhenCritical: TimeInterval = 2 * 60
    /// Below this, ending an agent frees too little to be worth its wake-up.
    static let smallest: UInt64 = 200 << 20
    static let settle: TimeInterval = 10
    /// How long the memory may take to come back before the next agent is considered anyway.
    static let patience: TimeInterval = 45
    /// An agent that wouldn't sleep, or was woken at once, is left alone this long.
    static let leaveAlone: TimeInterval = 10 * 60

    private var pending: (id: UUID, footprint: UInt64, since: Date)?
    private var readyAt = Date.distantPast
    private var skipped: [UUID: Date] = [:]

    var pendingID: UUID? { pending?.id }

    func isReady(now: Date) -> Bool { pending == nil && now >= readyAt }

    /// The agents that may sleep by size and quiet time, largest first.
    func order(_ candidates: [Candidate], level: MemoryPressure, now: Date) -> [UUID] {
        guard level >= .warning else { return [] }
        let quiet = level == .critical ? Self.quietWhenCritical : Self.quiet
        return candidates
            .filter { $0.quietFor >= quiet && $0.footprint >= Self.smallest && (skipped[$0.id].map { now >= $0 } ?? true) }
            .sorted { $0.footprint > $1.footprint }
            .map(\.id)
    }

    mutating func began(_ id: UUID, footprint: UInt64, now: Date) { pending = (id, footprint, now) }

    mutating func skip(_ id: UUID, now: Date) {
        skipped = skipped.filter { $0.value > now }
        skipped[id] = now + Self.leaveAlone
    }

    /// Whether the sleeping agent's memory is back. `footprint` is what its terminal still uses.
    mutating func check(footprint: UInt64, asleep: Bool, now: Date) -> Outcome? {
        guard let pending else { return nil }
        let isFreed = footprint <= pending.footprint / 2
        guard isFreed || !asleep || now.timeIntervalSince(pending.since) >= Self.patience else { return nil }
        if !asleep { skip(pending.id, now: now) }
        self.pending = nil
        readyAt = now + Self.settle
        return Outcome(id: pending.id, freed: pending.footprint - min(footprint, pending.footprint))
    }
}

/// One agent's processes taking a large share of the Mac while memory is short: said once, until
/// it has shrunk again, and never twice within `interval`.
struct HogWatch {
    static let share = 0.40, clearShare = 0.30
    static let interval: TimeInterval = 60 * 60

    private var told: [UUID: Date] = [:]
    private var open: Set<UUID> = []

    mutating func update(_ id: UUID, footprint: UInt64, total: UInt64, level: MemoryPressure, now: Date) -> Bool {
        guard total > 0 else { return false }
        let part = Double(footprint) / Double(total)
        if part < Self.clearShare { open.remove(id) }
        guard level >= .warning, part >= Self.share, !open.contains(id) else { return false }
        if let last = told[id], now.timeIntervalSince(last) < Self.interval { return false }
        open.insert(id)
        told[id] = now
        return true
    }

    mutating func keep(_ live: Set<UUID>) {
        told = told.filter { live.contains($0.key) }
        open.formIntersection(live)
    }
}
