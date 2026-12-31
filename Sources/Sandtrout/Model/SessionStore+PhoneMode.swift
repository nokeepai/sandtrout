import Foundation

/// A user request to open one Claude conversation. The phone connection itself is
/// managed outside Sandtrout. Even a successful Return is only evidence of submission.
struct PhoneHandoff: Equatable {
    enum Phase: Equatable {
        case queued, sending, submitted, cancelled, interrupted, unavailable

        var inFlight: Bool { self == .queued || self == .sending }

        var description: String {
            switch self {
            case .queued: return "Queued until this maker is connected and its prompt is free."
            case .sending: return "Submitting the Remote Control request…"
            case .submitted: return "Request submitted. Check Claude on your phone to confirm."
            case .cancelled: return "Request cancelled before sending."
            case .interrupted: return "Delivery unknown. Check this terminal and your phone before trying again."
            case .unavailable: return "Request stopped. Reopen the conversation and try again."
            }
        }
    }

    let messageID: String
    var conversation: String?
    let forMode: Bool
    var phase: Phase = .queued
}

/// Phone Mode: the user is away and steers Sandtrout from their phone through Naib, so
/// nothing should wait on the Mac. While it's on, Sandtrout approves agents' ordinary permission
/// requests itself, every agent's other waits (questions, risky requests) go to Naib,
/// and the app's own confirmations are skipped. Risky requests still need the user's yes, given
/// to Naib on their phone.
extension SessionStore {
    var isPhoneModeOn: Bool { phoneModeSince != nil }

    /// Phone Mode rides on Claude's Remote Control, so it exists only while Claude runs Naib.
    /// On the server Naib isn't this Mac's to open to the phone.
    var phoneModeAvailable: Bool { !naibIsAway && (naib?.kind ?? Self.naibKind) == .claude }

    /// The user's switch: Phone Mode on, and Naib's session opened to the phone with Remote Control.
    func startPhoneMode() {
        guard phoneModeAvailable, !isPhoneModeOn else { return }
        setPhoneMode(true)
        requestPhoneHandoff()
    }

    func requestPhoneHandoff() {
        guard isPhoneModeOn else { return }
        if let naib, !naib.isExitedProcess {
            remoteControlWhenNaibUp = false
            naib.openRemoteControl(forMode: true)
        } else {
            remoteControlWhenNaibUp = true
            if !naibNeedsChoice { startNaib() }
        }
    }

    /// While Phone Mode is on, Naib's terminal reads as unfocused to its CLI, so its pushes reach the phone.
    func syncNaibFocusForPhone() {
        (naib?.surface as? TerminalSurfaceView)?.reportsUnfocused = isPhoneModeOn
    }

    func setPhoneMode(_ on: Bool, now: Date = Date()) {
        defer { syncNaibFocusForPhone() }
        if on {
            guard phoneModeSince == nil, !naibIsAway else { return }
            phoneModeSince = now
            if naib == nil, !naibNeedsChoice { startNaib() }
            addToNaibDigest(NaibEvent(label: "tako", kind: .phoneMode(true)))
            // What's already waiting: ordinary requests are allowed, the rest go to Naib.
            for session in sessions where adoptIntoPhoneMode(session) {
                guard case .needsInput(let reason) = session.state else { continue }
                if let approval = approvals[session.id], approvesInPhoneMode(session, approval) {
                    _ = answer(session, .approve)
                } else {
                    _ = naibTakesWait(session, reason: reason, now: now)
                }
            }
        } else {
            guard phoneModeSince != nil else { return }
            remoteControlWhenNaibUp = false
            naib?.cancelPhoneHandoff(onlyForMode: true)
            phoneModeSince = nil
            phoneModeCameBack = false
            for session in sessions where session.delegation?.scope == .phoneMode {
                stopDelegating(session, why: "Phone Mode is off", tellNaib: false)
            }
            addToNaibDigest(NaibEvent(label: "tako", kind: .phoneMode(false)))
        }
    }

    /// Hands an agent's waits to Naib for as long as Phone Mode lasts; agents started
    /// while it's on are adopted on their first state change. Agents the user handed over with
    /// their own scope keep it. True when it adopted this one.
    @discardableResult
    func adoptIntoPhoneMode(_ session: TerminalSession) -> Bool {
        guard isPhoneModeOn, session.kind.isAgent, !session.isNaib, !session.isChromeHelper, session.delegation == nil else { return false }
        session.delegation = Delegation(scope: .phoneMode, note: nil)
        session.record(.note, "Naib handling: while Phone Mode is on")
        return true
    }

    /// Tools whose "permission" is really the agent asking the user something: approving them
    /// unseen would leave the question or plan on a screen nobody is looking at.
    static let asksTheUser: Set<String> = ["AskUserQuestion", "ExitPlanMode"]

    /// Ordinary requests Sandtrout allows itself in Phone Mode: anything Naib's guard
    /// wouldn't leave for the user, and never a question or a plan.
    func approvesInPhoneMode(_ session: TerminalSession, _ approval: PendingApproval) -> Bool {
        isPhoneModeOn && !session.isNaib && !Self.asksTheUser.contains(approval.toolName)
            && whyLeftToUser(session, approval) == nil
    }

    /// The app's own confirmations (starting servers and agents, closing terminals) have no one to
    /// answer them in Phone Mode; the user asked Naib from their phone instead.
    func confirmUnlessPhoneMode(_ title: String, _ message: String, completion: @escaping (Bool) -> Void) {
        if isPhoneModeOn { completion(true); return }
        confirm(title, message, completion: completion)
    }
}
