import AppKit
import UserNotifications

/// Where banners go. The real Notification Center outside tests; the unit-test host posted
/// ~230 real banners a day, with sound, from `dev.hyperterm.app.dev`, so it gets a sink that
/// drops them (or records them, in tests that check what would be shown).
@MainActor
protocol NotificationSink: AnyObject {
    func add(_ request: UNNotificationRequest)
    func removeDelivered(_ identifiers: [String])
}

@MainActor
final class SystemNotificationSink: NotificationSink {
    func add(_ request: UNNotificationRequest) { UNUserNotificationCenter.current().add(request) }
    func removeDelivered(_ identifiers: [String]) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
    }
}

@MainActor
final class RecordingNotificationSink: NotificationSink {
    private(set) var requests: [UNNotificationRequest] = []
    func add(_ request: UNNotificationRequest) { requests.append(request) }
    func removeDelivered(_ identifiers: [String]) {}
}

/// What became of one banner, for the agent that asked for it (notify_user).
enum BannerOutcome {
    case sent, held, inView, cardOnly

    var report: String {
        switch self {
        case .sent: return "notification sent, and your card is marked"
        case .held: return "your card is marked; the notification follows in a few seconds, together with other makers'"
        case .inView: return "the user has your terminal in front of them, so there was no notification; they can read what you print"
        case .cardOnly: return "your card is marked, but no notification was shown: Sandtrout shows one per turn"
        }
    }
}

/// macOS notifications and the Dock badge. Clicking a notification focuses its session;
/// approval notifications carry Allow / Deny buttons that answer the agent directly.
@MainActor
final class AttentionNotifier: NSObject, UNUserNotificationCenterDelegate {
    var onActivate: ((UUID) -> Void)?
    var onApprovalAction: ((UUID, PromptAnswer) -> Void)?
    /// A Sandtrout Link banner was clicked: show Naib, where its messages and approvals are.
    var onLinkActivate: (() -> Void)?
    /// A banner about something an agent asks Sandtrout itself to do was clicked: show the question.
    var onConfirmationActivate: (() -> Void)?
    /// A banner about a scheduled task was clicked: open that task.
    var onScheduleActivate: ((String) -> Void)?
    /// A banner about a request at the service on the server was clicked: show it in Settings.
    var onServerRequestActivate: (() -> Void)?
    /// The user raised today's limit for cloud boxes from its warning.
    var onCloudLimitRaised: (() -> Void)?
    /// Whether the user is looking at the session right now (its tile on screen in the key
    /// window): a banner would only repeat what they see.
    var isLooking: ((TerminalSession) -> Bool)?
    let sink: NotificationSink
    private var gate = NotificationGate()
    private var flushScheduled = false
    /// Who has a banner held at the gate, to ask when it goes out whether it is still true.
    private var held: [UUID: () -> TerminalSession?] = [:]
    /// The request each session's banner on screen is about. A banner left over from an earlier
    /// request must not answer the next one.
    private var bannerRequests: [UUID: UUID] = [:]
    /// Banners shown and held back since the last hourly health line (`takeCounts`): the gate's
    /// work, for `ht doctor`, without a log line per banner.
    private(set) var counts = NotificationCounts()

    private static let approvalCategory = "dev.sandtrout.approval"
    private static let allowAction = "allow"
    private static let denyAction = "deny"
    /// For a request too long for a banner: reading it comes before allowing it.
    private static let longApprovalCategory = "dev.sandtrout.approval.long"
    private static let showAction = "show"
    /// Today's limit for cloud boxes is near: one press raises it until midnight.
    private static let cloudLimitCategory = "dev.sandtrout.cloud.limit"
    private static let raiseAction = "raise-cloud-limit"

    init(sink: NotificationSink? = nil) {
        self.sink = sink ?? (TestHost.isActive ? RecordingNotificationSink() : SystemNotificationSink())
    }

    func requestAuthorization() {
        guard sink is SystemNotificationSink else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let allow = UNNotificationAction(identifier: Self.allowAction, title: "Allow", options: [])
        let deny = UNNotificationAction(identifier: Self.denyAction, title: "Deny", options: [.destructive])
        let category = UNNotificationCategory(identifier: Self.approvalCategory, actions: [allow, deny], intentIdentifiers: [], options: [])
        let show = UNNotificationAction(identifier: Self.showAction, title: "Read it", options: [.foreground])
        let long = UNNotificationCategory(identifier: Self.longApprovalCategory, actions: [show, deny], intentIdentifiers: [], options: [])
        let raise = UNNotificationAction(identifier: Self.raiseAction, title: "Raise for today", options: [.authenticationRequired])
        let limit = UNNotificationCategory(identifier: Self.cloudLimitCategory, actions: [raise], intentIdentifiers: [], options: [])
        center.setNotificationCategories([category, long, limit])
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    /// `foreground` banners also show while Sandtrout is active (for sessions you aren't looking at).
    /// Each goes through the gate: once per turn per kind, never for a session in view, and a
    /// burst becomes one banner.
    @discardableResult
    func post(session: TerminalSession, title: String, body: String, foreground: Bool,
              kind: NotificationGate.Kind, now: Date = Date()) -> BannerOutcome {
        if NSApp.isActive && !foreground || isLooking?(session) == true {
            counts.inView += 1
            return .inView
        }
        let item = NotificationGate.Item(sessionID: session.id, label: session.label, kind: kind, title: title, body: body)
        switch gate.offer(item, now: now) {
        case .deliver(let delivery):
            show(delivery)
            return .sent
        case .hold(let until):
            held[session.id] = { [weak session] in session }
            scheduleFlush(at: until)
            return .held
        case .drop:
            counts.repeats += 1
            return .cardOnly
        }
    }

    /// The session's user turn began: it may tell the user each kind once more.
    func turnStarted(_ session: TerminalSession) { gate.turnStarted(session.id) }

    func sessionClosed(_ session: TerminalSession) { gate.forget(session.id) }

    /// The counts so far, starting new ones.
    func takeCounts() -> NotificationCounts {
        defer { counts = NotificationCounts() }
        return counts
    }

    /// Sends what the gate held back, coalesced.
    func flushHeld(now: Date = Date()) {
        flushScheduled = false
        let sessions = held
        held = [:]
        let delivery = gate.flush(now: now) { item in
            guard item.kind == .needsYou else { return true }
            guard let session = sessions[item.sessionID]?() else { return false }
            // A request held since then has a banner of its own.
            let current = session.state.needsAttention && !session.hasHookApproval && self.isLooking?(session) != true
            if !current { self.counts.outdated += 1 }
            return current
        }
        if let delivery { show(delivery) }
    }

    private func scheduleFlush(at date: Date) {
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.1, date.timeIntervalSinceNow)) { [weak self] in
            self?.flushHeld()
        }
    }

    private func show(_ delivery: NotificationGate.Delivery) {
        counts.sent += 1
        // Held ones coalesced into this banner were suppressed as banners of their own.
        counts.joined += max(0, delivery.count - 1)
        deliver(identifier: UUID().uuidString, session: delivery.sessionID, title: delivery.title, body: delivery.body)
    }

    /// An approval banner, always shown: the agent is blocked until someone answers.
    func postApproval(session: TerminalSession, id: UUID, tool: String, request: RequestDetail) {
        // The dialog is on screen in front of them.
        if isLooking?(session) == true { return }
        let banner = ApprovalBanner(label: session.label, tool: tool, request: request,
                                    question: session.pendingQuestion, plan: session.pendingPlan)
        bannerRequests[session.id] = id
        let category: String?
        switch banner.answers {
        case .allowOrDeny: category = Self.approvalCategory
        case .readOrDeny: category = Self.longApprovalCategory
        case .open: category = nil
        }
        deliver(identifier: approvalIdentifier(session), session: session.id, title: banner.title, subtitle: banner.subtitle,
                body: banner.body, category: category, request: id)
        if !NSApp.isActive, sink is SystemNotificationSink { NSApp.requestUserAttention(.criticalRequest) }
    }

    /// Sandtrout Link news, which belongs to no session: a friend's message while Naib is away, a
    /// pair request, a message waiting for the user's approval. Always shown; `identifier`
    /// replaces an earlier banner about the same thing.
    func postLink(identifier: String, title: String, body: String) {
        deliver(identifier: "link-" + identifier, session: nil, title: title, body: body)
    }

    /// An agent asks Sandtrout to do something that needs the user's yes, and they are in another app.
    func postConfirmation(id: UUID, title: String, body: String) {
        let shown = RequestDetail(summary: body).preview(rows: ApprovalBanner.rows, columns: ApprovalBanner.columns)
        deliver(identifier: "confirm-" + id.uuidString, session: nil, title: title,
                subtitle: shown.isWhole ? "" : ApprovalBanner.partial, body: shown.lines.joined(separator: "\n"), confirmation: true)
    }

    /// Belongs to every box, not to one agent, and replaces the earlier warning of the day.
    func postCloudLimit(title: String, body: String, limit: Double) {
        deliver(identifier: "cloud-limit", session: nil, title: title, body: body, category: Self.cloudLimitCategory, cloudLimit: limit)
    }

    /// A scheduled task's run failed on the server. It replaces the banner about an earlier run.
    func postScheduleFailure(_ task: ScheduledTask) {
        guard let run = task.lastRun else { return }
        let what = run.state == .timedOut ? "took longer than its time limit" : "failed"
        deliver(identifier: "schedule-" + task.name, session: nil, title: "\(task.name) \(what)",
                body: "Click to see what happened." + (task.enabled ? " It runs again on its timer." : ""), schedule: task.name)
    }

    /// Requests that wait at the service on the server, each told once. No buttons: they are
    /// answered only where the whole request can be read.
    func postServerRequests(_ requests: [BrainApproval]) {
        // Many at once, as after a night: one banner says so.
        guard requests.count <= 3 else {
            return deliver(identifier: Self.serverRequests, session: nil, title: "\(requests.count) requests wait on your server",
                           body: "Click to read and answer them.", serverRequest: true)
        }
        for request in requests {
            deliver(identifier: Self.serverRequest + request.id, session: nil, title: "@\(BrainWords.clean(request.agent)) on your server asks",
                    body: String(BrainWords.clean(request.summary).prefix(200)) + "\nClick to read and answer it.", serverRequest: true)
        }
    }

    /// Takes away what another window answered, or what is over.
    func clearServerRequests(_ ids: [String]) { sink.removeDelivered(ids.map { Self.serverRequest + $0 }) }
    func clearServerSummary() { sink.removeDelivered([Self.serverRequests]) }
    private static let serverRequest = "server-request-"
    private static let serverRequests = "server-requests"

    func clearConfirmation(id: UUID) { sink.removeDelivered(["confirm-" + id.uuidString]) }

    /// Allow or Deny was pressed on a banner about `request`. False when that request is no longer
    /// the one waiting, so nothing was answered.
    func answer(_ answer: PromptAnswer, session: UUID, request: UUID?) -> Bool {
        guard let request, bannerRequests[session] == request else { return false }
        onApprovalAction?(session, answer)
        return true
    }

    func clearApproval(session: TerminalSession) {
        bannerRequests[session.id] = nil
        sink.removeDelivered([approvalIdentifier(session)])
    }

    func updateBadge(count: Int) {
        guard sink is SystemNotificationSink else { return }
        NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
    }

    private func approvalIdentifier(_ session: TerminalSession) -> String { "approval-\(session.id.uuidString)" }

    private func deliver(identifier: String, session: UUID?, title: String, subtitle: String = "", body: String,
                         category: String? = nil, request approval: UUID? = nil, confirmation: Bool = false, cloudLimit: Double? = nil,
                         schedule: String? = nil, serverRequest: Bool = false) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        content.body = body
        content.sound = .default
        var info: [String: Any] = session.map { ["session": $0.uuidString] } ?? cloudLimit.map { ["cloudLimit": $0, "offered": Date()] }
            ?? schedule.map { ["schedule": $0] } ?? [serverRequest ? "serverRequest" : confirmation ? "confirmation" : "link": true]
        if let approval { info["request"] = approval.uuidString }
        content.userInfo = info
        content.threadIdentifier = session?.uuidString ?? (confirmation ? "sandtrout-confirmation" : cloudLimit != nil ? "sandtrout-cloud" : schedule != nil ? "tako-schedule" : serverRequest ? "sandtrout-server" : "sandtrout-link")
        if let category { content.categoryIdentifier = category }
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        sink.add(request)
        guard sink is SystemNotificationSink else { return }
        // Approvals and confirmations ask for attention themselves, and more insistently.
        if !NSApp.isActive && approval == nil && !confirmation { NSApp.requestUserAttention(.informationalRequest) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let raw = info["session"] as? String
        let request = (info["request"] as? String).flatMap(UUID.init(uuidString:))
        let isLink = info["link"] != nil, isConfirmation = info["confirmation"] != nil
        let isServerRequest = info["serverRequest"] != nil
        let action = response.actionIdentifier
        let schedule = info["schedule"] as? String
        let cloudLimit = info["cloudLimit"] as? Double, offered = info["offered"] as? Date
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let cloudLimit {
                    guard action == Self.raiseAction else { return NSApp.activate(ignoringOtherApps: true) }
                    if CloudSettings.raiseToday(from: cloudLimit, offered: offered ?? .distantPast) != nil { self.onCloudLimitRaised?() }
                    return
                }
                if let schedule {
                    NSApp.activate(ignoringOtherApps: true)
                    self.onScheduleActivate?(schedule)
                    return
                }
                if isServerRequest {
                    NSApp.activate(ignoringOtherApps: true)
                    self.onServerRequestActivate?()
                    return
                }
                if isLink {
                    NSApp.activate(ignoringOtherApps: true)
                    self.onLinkActivate?()
                    return
                }
                if isConfirmation {
                    NSApp.activate(ignoringOtherApps: true)
                    self.onConfirmationActivate?()
                    return
                }
                guard let raw, let id = UUID(uuidString: raw) else { return }
                let answer: PromptAnswer? = action == Self.allowAction ? .approve : action == Self.denyAction ? .deny : nil
                if let answer, self.answer(answer, session: id, request: request) { return }
                // Clicked, or about a request that is no longer the one waiting: show what is.
                NSApp.activate(ignoringOtherApps: true)
                self.onActivate?(id)
            }
        }
        completionHandler()
    }
}

/// Banners shown, and those that weren't by why.
struct NotificationCounts: Equatable, Sendable {
    var sent = 0
    /// The user was looking at the agent, or at Sandtrout.
    var inView = 0
    /// The same news again, or right after another banner of that agent.
    var repeats = 0
    /// Told together with others in one banner.
    var joined = 0
    /// Settled before the banner went out.
    var outdated = 0
    /// From a Sandtrout that logged only the sum.
    var unexplained = 0

    var suppressed: Int { inView + repeats + joined + outdated + unexplained }

    /// "4 repeats, 2 in view".
    var reasons: String {
        [(repeats, "repeats"), (inView, "in view"), (joined, "told in a joint banner"), (outdated, "settled before they went out"),
         (unexplained, "without a logged reason")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
    }

    var fields: [String: Any] {
        ["notified": sent, "suppressed": suppressed, "in_view": inView, "repeats": repeats, "joined": joined, "outdated": outdated]
    }

    mutating func add(_ event: LoggedEvent) {
        sent += event.int("notified") ?? 0
        let known = [event.int("in_view"), event.int("repeats"), event.int("joined"), event.int("outdated")].map { $0 ?? 0 }
        inView += known[0]
        repeats += known[1]
        joined += known[2]
        outdated += known[3]
        unexplained += max(0, (event.int("suppressed") ?? 0) - known.reduce(0, +))
    }
}
