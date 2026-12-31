import Foundation

/// A read is a snapshot of one private queue. A write carries the identity of the task and
/// brief the owner saw. A delayed SSH connection must never target a replacement task or run.
struct AutomationThread: Decodable {
    /// The worker records the plan independently of model prose and the raw patch.
    struct Evidence: Decodable {
        let base: String
        let method: String
        let metric: String
        let baseline: String
        let checks: [String]
        let paths: [String]
        let search: String
        let holdout: String
        let notes: [String]
        struct SizeChange: Decodable {
            let before: Int
            let after: Int
            var reduction: Double { Double(before - after) / Double(before) }
        }
        var sizeChange: SizeChange? = nil
        struct MobileChange: Decodable {
            let before: [Double]
            let after: [Double]
            let threshold: Double
            var pages: [String]? = nil

            func page(_ index: Int) -> String {
                guard let pages, pages.count == 3, pages.indices.contains(index),
                      pages[index].hasPrefix("/") else { return "Page \(index + 1)" }
                return pages[index]
            }

            /// Different pages have different baselines. The statistic is the
            /// median of the three paired gains, never a ratio of two medians.
            var confirmedGain: Double? {
                guard before.count == 3, after.count == 3, (0.05..<1).contains(threshold),
                      (before + after).allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
                let gains = zip(before, after).map { ($0.0 - $0.1) / $0.0 }.sorted()
                guard gains[0] > 0, gains[1] >= threshold else { return nil }
                return gains[1]
            }
        }
        var mobileChange: MobileChange? = nil

        /// Never infer a measured gain from a reviewer’s prose.
        var measuredSaving: SizeChange? {
            guard method == "bytes" || method == "gzip", let sizeChange,
                  sizeChange.before > 0, sizeChange.after >= 0, sizeChange.after < sizeChange.before else { return nil }
            return sizeChange
        }

        var source: String {
            switch method {
            case "bytes": return "Sandtrout measured file size"
            case "gzip": return "Sandtrout measured compressed size"
            case "mobile_lcp": return "Mobile browser lab"
            case "review": return "Maker judgment"
            case "higher", "lower": return "Maker-reported measurement"
            default: return "Review the evidence"
            }
        }
    }

    struct Event: Decodable, Identifiable {
        let id: Int
        let created: Date
        let scope: String
        let text: String
        let state: String
        let detail: String
        var questionId: Int? = nil

        var status: String {
            switch state {
            case "pending": return scope == "next" ? "Saved for next run" : "Waiting for maker"
            case "claimed": return "Included at start"
            case "submitted": return "Accepted by Codex"
            case "rejected": return "Not accepted"
            case "unconfirmed": return "Unconfirmed"
            case "interrupted": return "Stopped"
            case "waiting": return "Queued"
            case "answering": return "Answering"
            case "answered": return "Answered"
            default: return state.capitalized
            }
        }
    }
    let key: String
    let revision: Int
    let brief: String
    let online: Bool
    let queued: Bool
    let stopping: Bool
    let truncated: Bool
    let history: [ScheduledTask.Run]
    let events: [Event]
    let result: String
    var timeoutSeconds: Int? = nil
    var runBrief: String? = nil
    var evidence: Evidence? = nil
    /// Missing on hosts without discussion support.
    var discussion: [Event]? = nil
    /// Kept separate so a long activity log cannot hide an instruction about to be used.
    var pendingNotes: [Event]? = nil
    /// Present only before the first run, on a worker with versioned controls.
    var firstRun: ScheduledTask? = nil
    var controlId: String? = nil

    func firstTask(named name: String, mode: String?) -> ScheduledTask? {
        guard history.isEmpty, let task = firstRun, task.isAutomation, task.name == name,
              task.mode == mode, task.lastRun == nil, task.queued == queued,
              controlId == nil || controlId == task.controlId else { return nil }
        return task
    }

    func canStartFirst(_ task: ScheduledTask) -> Bool {
        online && !stopping && !task.isBusy && task.controlId?.isEmpty == false
            && firstTask(named: task.name, mode: task.mode) == task
    }

    var openQuestion: Event? {
        discussion?.last { $0.scope == "question" && ["waiting", "answering", "stopping"].contains($0.state) }
    }

    var questions: [Event] { discussion?.filter { $0.scope == "question" } ?? [] }

    func clarifications(_ question: Int) -> [Event] {
        discussion?.filter { $0.scope == "clarify" && $0.questionId == question } ?? []
    }

    func run(_ selected: Int?) -> ScheduledTask.Run? {
        history.first { selected == nil || $0.id == selected }
    }

    func displayedBrief(_ selected: Int?) -> String? {
        if selected == nil { return brief }
        return runBrief ?? events.last { $0.scope == "brief" }?.text
    }

    var active: Int? {
        guard let last = history.first, last.state == .running else { return nil }
        return last.id
    }

    var patch: String? {
        guard let marker = result.range(of: "\n--- patch ---\n"), marker.upperBound < result.endIndex else { return nil }
        return String(result[marker.upperBound...])
    }

    func reviewPatch(mode: String?, run: ScheduledTask.Run?) -> String? {
        guard let run, run.state == .succeeded,
              mode == "climb" || (mode == "goal" && (run.goal == nil || run.goalPhase == "review")),
              let patch, patch.hasPrefix("diff --git ") else { return nil }
        return patch
    }

    var reviewing: Bool {
        guard let run = history.first, run.state == .running else { return false }
        return run.goalPhase == "confirming" || (run.goalPhase == "comparing" && run.goal?.attempt == run.goal?.limit)
    }

    func receipt(_ id: Int) -> String? {
        guard let event = events.first(where: { $0.id == id }) else { return nil }
        switch event.state {
        case "submitted": return "Codex accepted your message for this turn."
        case "unconfirmed", "rejected": return "Delivery wasn’t confirmed. Your message won’t carry over."
        case "saved": return "Saved for future runs."
        case "stopping": return "Stop requested."
        case "removed": return "Saved note removed. The timer and queue are unchanged."
        default: return event.status + "."
        }
    }
}

/// Drafts live only in the open task window. A timer firing mid-sentence must not change
/// who receives the message, even if the owner closes and reopens the conversation.
struct AutomationDraft {
    var text = ""
    var scope = AutomationRequest.Scope.next
    private var key: String?
    private var revision: Int?
    private var latest: Int?
    private var active: Int?
    private var controlId: String?
    var uncertain: AutomationRequest?

    var editing: Bool { scope == .always }
    var hasContent: Bool { !text.isEmpty || editing || uncertain != nil }

    mutating func bind(to snapshot: AutomationThread, scope: AutomationRequest.Scope) {
        self.scope = scope
        key = snapshot.key
        revision = snapshot.revision
        latest = snapshot.history.first?.id
        active = snapshot.active
        controlId = snapshot.controlId
    }

    mutating func reset(_ snapshot: AutomationThread) {
        self = AutomationDraft()
        bind(to: snapshot, scope: snapshot.active != nil && !snapshot.reviewing && !snapshot.stopping ? .now : .next)
    }

    func needsDestination(_ snapshot: AutomationThread) -> Bool {
        guard !editing, uncertain == nil else { return false }
        return key != snapshot.key || revision != snapshot.revision || latest != snapshot.history.first?.id
            || active != snapshot.active || (scope == .now && (snapshot.reviewing || snapshot.stopping))
            || (scope == .ask && (snapshot.queued || controlId != snapshot.controlId))
    }

    func issue(_ snapshot: AutomationThread) -> String? {
        if key != snapshot.key || revision != snapshot.revision { return "The standing instructions changed." }
        if editing && (snapshot.active != nil || snapshot.queued) { return "Wait for the run to finish before editing." }
        if !editing && (latest != snapshot.history.first?.id || active != snapshot.active) {
            return "The run changed while you were writing."
        }
        if scope == .now && (snapshot.reviewing || snapshot.stopping) { return "This run can’t take more messages." }
        if scope == .ask && snapshot.queued { return "A run is already queued." }
        if scope == .ask && controlId != snapshot.controlId { return "The task settings or saved notes changed." }
        if text.utf8.count > (editing ? 8192 : 4096) { return "Shorten this to \(editing ? 8 : 4) KB." }
        if text.contains("\0") { return "Remove the unsupported null character." }
        return nil
    }

    func canSend(_ snapshot: AutomationThread) -> Bool {
        guard uncertain == nil, issue(snapshot) == nil, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return false }
        if editing || scope == .next { return true }
        return snapshot.online && !snapshot.stopping && !snapshot.queued && (scope == .now) == (snapshot.active != nil)
    }
}

struct AutomationRequest: Encodable, Equatable {
    enum Scope: String, Encodable {
        case now, next, always, stop, ask, question, clarify, withdraw
        case cancelQuestion = "cancel_question"
    }
    let key: String
    /// Newer workers can include the thread at the moment they accept a message.
    let includeThread = true
    let revision: Int
    let request: String
    let scope: Scope
    let runId: Int?
    let questionId: Int?
    let noteId: Int?
    let afterRun: Int?
    let controlId: String?
    let text: String

    enum CodingKeys: String, CodingKey {
        case key, revision, request, scope, text
        case includeThread = "include_thread"
        case runId = "run_id"
        case questionId = "question_id"
        case noteId = "note_id"
        case afterRun = "after_run"
        case controlId = "control_id"
    }

    init(_ thread: AutomationThread, scope: Scope, text: String, discussing: Int? = nil, note: Int? = nil) {
        key = thread.key
        revision = thread.revision
        request = UUID().uuidString
        self.scope = scope
        afterRun = [.ask, .always, .next].contains(scope) ? thread.history.first?.id ?? 0 : nil
        controlId = scope == .ask ? thread.controlId : nil
        switch scope {
        case .now, .stop: runId = thread.active
        case .question, .clarify, .cancelQuestion: runId = discussing
        default: runId = nil
        }
        questionId = scope == .clarify || scope == .cancelQuestion ? thread.openQuestion?.id : nil
        noteId = scope == .withdraw ? note : nil
        self.text = text
    }
}

/// A late clarification cannot become a second billable question just because the
/// first answer arrived while the owner was typing.
struct DiscussionDraft {
    var text = ""
    var uncertain: AutomationRequest?
    private var target: Int?
    private var latest: Int?

    var hasContent: Bool { !text.isEmpty || uncertain != nil }

    mutating func bind(_ thread: AutomationThread) {
        target = thread.openQuestion?.id
        latest = thread.questions.last?.id
    }

    func moved(_ thread: AutomationThread) -> Bool {
        !text.isEmpty && (target != thread.openQuestion?.id || latest != thread.questions.last?.id)
    }

    func issue(_ thread: AutomationThread) -> String? {
        guard thread.online else { return "The worker is offline." }
        if moved(thread) { return "The answer changed. Check the destination before sending." }
        if let question = thread.openQuestion {
            if question.state == "stopping" { return "Stopping the answer…" }
            if thread.clarifications(question.id).count >= 3 { return "Wait for this answer before sending more." }
        } else if thread.questions.count >= 12 { return "This discussion has reached its 12-question limit." }
        if text.utf8.count > 2048 || text.contains("\0") { return "Use up to 2 KB of plain text." }
        return nil
    }

    func request(_ thread: AutomationThread, run: Int) -> AutomationRequest? {
        guard let record = thread.run(run), record.state != .running, thread.discussion != nil,
              issue(thread) == nil, uncertain == nil, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return AutomationRequest(thread, scope: target == nil ? .question : .clarify, text: text, discussing: run)
    }
}
