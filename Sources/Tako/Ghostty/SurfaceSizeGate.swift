import Foundation

/// Decides when a terminal's new size goes to libghostty. Each one makes the program inside redraw,
/// and a window resize, a divider drag or an animated layout brings one per frame. So a size on its
/// own goes at once, and while they keep coming one goes every `interval`, the last one always.
struct SurfaceSizeGate {
    static let interval: TimeInterval = 0.075
    /// A new terminal is laid out in a few steps, and its program must start at the real size:
    /// this soon after the first one, nothing waits.
    static let settling: TimeInterval = 0.5

    enum Decision: Equatable {
        /// libghostty has this size already.
        case skip
        case send
        /// Ask `due` again after this long.
        case wait(TimeInterval)
    }

    private var sent: NSSize?
    private var waiting: NSSize?
    private var firstSentAt: TimeInterval = 0
    private var sentAt: TimeInterval = 0

    mutating func offer(_ size: NSSize, at now: TimeInterval) -> Decision {
        guard size != sent else {
            waiting = nil
            return .skip
        }
        guard sent != nil, now - firstSentAt >= Self.settling, now - sentAt < Self.interval else {
            if sent == nil { firstSentAt = now }
            record(size, at: now)
            return .send
        }
        waiting = size
        return .wait(sentAt + Self.interval - now)
    }

    /// The size that waited, if it is still the one to send.
    mutating func due(at now: TimeInterval) -> NSSize? {
        guard let size = waiting else { return nil }
        record(size, at: now)
        return size
    }

    private mutating func record(_ size: NSSize, at now: TimeInterval) {
        sent = size
        sentAt = now
        waiting = nil
    }
}
