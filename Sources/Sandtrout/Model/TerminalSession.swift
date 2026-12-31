import AppKit
import Combine

/// Keep the draft across tab switches without redrawing the entire sidebar on each keystroke.
@MainActor
final class InspectorMessage: ObservableObject {
    @Published var draft = ""
    @Published private(set) var receipt: Delivery?
    private var tracking = Set<String>()
    @Published private var review: [(message: AgentMessage, outcome: MessageOutcome)] = []

    var interrupted: AgentMessage? { review.first?.message }
    var interruptedCount: Int { review.count }
    var interruptedFailure: String? { review.first?.outcome.failure }
    func tracks(_ id: String) -> Bool { tracking.contains(id) }

    func restoreTracking(_ message: AgentMessage) {
        guard message.from == nil else { return }
        tracking.insert(message.id)
        if receipt == nil { receipt = Delivery(id: message.id, outcome: .queued, reply: "") }
    }

    /// A late failure must not replace the newest receipt or an unfinished draft.
    func keepForReview(_ message: AgentMessage, outcome: MessageOutcome) {
        guard tracks(message.id) else { return }
        review.append((message, outcome))
    }

    func recoverDraft() {
        guard draft.isEmpty, let interrupted else { return }
        draft = interrupted.text
        review.removeFirst()
    }

    func dismissInterrupted(_ id: String) {
        if interrupted?.id == id { review.removeFirst() }
    }

    /// `keepsDraft`: what was sent isn't the draft, which stays.
    func track(_ sent: Delivery, typing: Bool, keepsDraft: Bool = false) {
        receipt = typing ? Delivery(id: sent.id, outcome: .channelUnconfirmed, reply: "") : sent
        if typing || !sent.outcome.isFinal { tracking.insert(sent.id) }
        if sent.accepted, !keepsDraft { draft = "" }
    }

    func update(_ id: String, _ outcome: MessageOutcome) {
        if outcome.isFinal { tracking.remove(id) }
        guard receipt?.id == id else { return }
        receipt = Delivery(id: id, outcome: outcome, reply: "")
    }
}

/// A running Claude subagent.
struct Helper: Identifiable {
    let id: String
    let type: String
    let startedAt: Date
}

/// One labeled terminal: its launch spec, its live libghostty surface, and what it's doing.
@MainActor
final class TerminalSession: ObservableObject, Identifiable {
    let id: UUID
    /// Fixed for the session's life, and kept beside the spec: these are read many times for every
    /// hook, and reading them from `spec` copied all of it each time.
    let kind: SessionKind
    let isNaib: Bool
    /// Works in the user's own Chrome for a cloud agent: only the user answers it (ChromeHelpers).
    let isChromeHelper: Bool
    @Published var spec: LaunchSpec
    @Published private(set) var state: AgentState = .starting
    @Published private(set) var stateSource = "launch"
    @Published private(set) var stateChangedAt = Date()
    @Published var summary: String? {
        didSet {
            guard summary != oldValue else { return }
            spec.summary = summary
            store?.persist()
        }
    }
    /// Not published: agent TUIs animate their title many times a second and no view shows it.
    private(set) var title: String = ""
    @Published var ports: [Int] = []
    /// Ports it listens on at its box that aren't open on this Mac, so `ports` doesn't have them.
    @Published var boxPorts: [BoxPort] = []
    /// Whether `ports` are those of the process it runs now.
    var portsSeen = PortsSeen()
    @Published var foregroundProcess: String?
    /// Background shells under the agent CLI, from the last process snapshot (see `canSleep`).
    var backgroundShells = 0 {
        didSet {
            guard (spec.isUnderLead || !backgroundJobs.isEmpty), (oldValue == 0) != (backgroundShells == 0) else { return }
            objectWillChange.send()
            if spec.isUnderLead && backgroundShells == 0 { store?.scheduleHelperSleep(self) }
        }
    }
    /// Scripts running in a shell or server terminal, from the last process snapshot.
    var nestedShells = 0
    /// The agent CLI someone started by hand in this shell ("agy"), from the last process snapshot.
    var agentCLI: String?
    @Published var unread = false
    /// Finished a turn the user hasn't looked at since: its tile is marked until they do.
    @Published var finishedUnseen = false
    /// What the agent is doing this moment ("Bash: pnpm test"), from tool-use hooks.
    @Published var activity: String?
    /// The agent's own one-line status, posted with the set_status tool.
    @Published var agentStatus: String?
    /// What is wrong with the cloud box it runs on, while it lasts (`BoxRoom`).
    @Published var boxNote: String?
    /// Set while a server agent seems at work but nothing can be heard of it (CloudSessions).
    @Published var silence: Silence?
    /// Its window lost the server, while the agent may well go on there.
    @Published private(set) var isWindowCut = false
    private var windowCutSince: Date?
    private var wasAttached = false
    /// The request an agent is blocked on ("Bash: pnpm prisma migrate dev"), when known.
    @Published var pendingRequest: String? {
        // The call belongs to the line describing it; set it after this one.
        didSet {
            if pendingRequest != oldValue { requestID = nil }
            if pendingCall?.summary != pendingRequest { pendingCall = nil }
        }
    }
    /// The tool call that request is about.
    var pendingCall: PendingToolCall? { didSet { if pendingCall !== oldValue { requestID = nil } } }
    /// What Naib calls that request by, once it was shown one (NaibRequestID). The next one gets another.
    var requestID: String?
    /// All of that request, for whoever is about to allow it.
    var pendingDetail: RequestDetail? { pendingCall?.detail }
    /// The request whose card shows all of it. Another request's starts closed.
    @Published var openedRequest: OpenedRequest?
    /// Which request of several this is, while more wait in line behind it.
    @Published var approvalPlace: ApprovalPlace?
    /// What the agent asked with AskUserQuestion, while it waits for the answer.
    @Published var pendingQuestion: PendingQuestion?
    /// The user handed this session's waits to Naib (saved with Naib's desk).
    @Published var delegation: Delegation? {
        didSet {
            // A Chrome helper's waits are the user's alone, whoever tries to hand them over.
            if isChromeHelper, delegation != nil { delegation = nil }
            if delegation != oldValue { store?.deskChanged() }
        }
    }
    /// True while a PermissionRequest hook is held open, so approvals go through the CLI's API.
    @Published var hasHookApproval = false
    /// A held request nobody answered in time: Sandtrout let go of it, and the agent's own prompt is
    /// what is left. Shown until the agent stops waiting.
    @Published var expiredRequest: ExpiredRequest?
    /// What its new worktree on the server really began from, as "origin/main 1a2b3c4".
    var beganFrom: String?
    /// A server agent's request just answered from Sandtrout: the answer may still be on its way.
    var answerOnItsWay: (summary: String, at: Date)?
    /// The tool call the held hook asks about, so a parallel tool finishing doesn't release it.
    var heldToolCall: HeldToolCall?
    /// Calls allowed from Sandtrout and not yet reported done: one finishing says nothing about the
    /// next request, which may be held by then.
    var allowedToolCalls: [HeldToolCall] = []
    @Published var git: GitInfo?
    @Published var timeline: [TimelineEvent] = []
    @Published var usage = UsageSnapshot()
    @Published var tasks = TaskProgress()
    /// An agent of the server's service only.
    @Published var brainFacts: BrainFacts?
    /// Claude subagents started and not yet stopped, by agent id. Background ones keep working
    /// after the session's own turn ends, so it isn't done while any remain.
    @Published var runningSubagents: [String: Subagent] = [:]
    @Published var testEvidence: TestEvidence?
    @Published var diffStat: DiffStat?
    /// A server agent's changes as last read there; `workOnServer` is what to show.
    @Published var serverWork: ServerWork?
    /// Worktree agents: what closing would lose (uncommitted files, commits not in the base).
    @Published var atRisk: WorkAtRisk?
    /// The running subagents as sidebar rows, oldest first.
    var helpers: [Helper] {
        runningSubagents.map { Helper(id: $0.key, type: $0.value.type, startedAt: $0.value.startedAt) }
            .sorted { $0.startedAt < $1.startedAt }
    }
    /// Finished a turn with changes that the user hasn't opened in review yet.
    @Published var readyForReview = false
    /// This agent changed files since the user last opened its review, whatever turns came after.
    var hasUnreviewedWork = false
    /// An edit tool ran in the current turn.
    var editedThisTurn = false
    /// Servers normally sit in the canvas's strip; pinned ones get a grid tile.
    @Published var pinnedToGrid = false
    /// Popped out of the canvas into its own window (in memory only; it rejoins the grid on relaunch).
    @Published var isDetached = false
    /// When the user last looked at this session; the recap covers events after it.
    @Published var lastViewedAt = Date()
    /// Checkpointed turns, oldest first (git workspaces only).
    @Published var turns: [Checkpoints.Turn] = []
    /// The plan an agent in plan mode is waiting to have approved.
    @Published var pendingPlan: String?
    /// Set while a "continue at reset" is scheduled after a usage limit. Saved with the session,
    /// since most resets are days away and Sandtrout may restart before then.
    var resumeAt: Date? {
        get { spec.resumeAt }
        set { spec.resumeAt = newValue }
    }
    /// The usage limit its last turn stopped on, until it works again.
    @Published var limitStop: LimitStop?
    /// Its last turn failed because its account isn't signed in any more.
    @Published var signInNeeded = false
    /// Being taken to another account: its CLI is ending and nothing may be typed or reported.
    private(set) var isMoving = false
    /// On its way to a cloud box or back (SessionStore+CloudMove). Its messages wait meanwhile.
    /// Includes the initial project check, before the move can hold input.
    @Published var cloudMoveIssue: CloudMoveIssue?
    @Published var cloudMoveTarget: MoveRecord.Direction?
    @Published var cloudMove: CloudMoveProgress?

    /// It is at work again, or somewhere else: what stopped it, and a scheduled continue, are past.
    func forgetFailure() {
        if limitStop != nil { limitStop = nil }
        if signInNeeded { signInNeeded = false }
        if resumeAt != nil { resumeAt = nil; store?.persist() }
    }
    /// Review comments drafted in the Changes tab and not yet sent.
    @Published var reviewComments: [ReviewComment] = []
    /// Files that would conflict with each other live agent's workspace, by session.
    @Published var overlaps: [UUID: [String]] = [:]
    /// The agent CLI quit to free its memory; its screen stays and its conversation resumes on
    /// the next message or keystroke. Status events are ignored meanwhile.
    @Published private(set) var isAsleep = false
    /// Asleep only because agents start a few at a time after a restart: it wakes in its turn.
    var startsByItself = false
    /// Relaunched from sleep and not yet at its prompt; keystrokes wait in `wakeDraft`.
    @Published private(set) var isWaking = false
    /// What the user typed while it slept or woke, put in the agent's prompt once it is ready.
    private var wakeDraft = "" {
        didSet { if wakeDraft != oldValue { store?.keepTyped(wakeDraft, of: self) } }
    }
    /// The screen text when it fell asleep, for readers (the terminal itself now holds a shell).
    private(set) var asleepScreen: String?

    /// Whether the agent CLI process has been seen running in this terminal.
    var agentProcessSeen = false
    /// Started again by a move (CloudMove): it was at rest when it left, and has been given nothing
    /// to do since. What it was asked before is no sign of work.
    var cameAtRest = false
    /// What a CLI that is up and shows its prompt is doing, before its first hook says so.
    var stateOnceUp: AgentState { !cameAtRest && timeline.contains { $0.kind == .prompt } ? .working : .idle }

    private(set) var createdAt = Date()
    /// Hook ordering: events stamped earlier than the newest applied one are stale.
    var lastHookSentAt: UInt64 = 0
    var lastHookAt = Date.distantPast
    /// The current turn was started by another agent's message, not the user.
    var turnIsMessage = false
    /// The agent's whole closing message for its last turn (Stop's last_assistant_message);
    /// `summary` holds only its first line. Cleared when a turn starts.
    var lastReply: String? { didSet { if lastReply != nil { replyCount += 1 } } }
    /// How many closing messages this agent has reported. An agent can go from working to idle
    /// again without a new one (a background task ending, a restart on the same conversation),
    /// and Naib shouldn't hear the old one twice.
    private(set) var replyCount = 0
    /// The reply the user said needs no answer, by its count (SessionStore+Groups).
    var settledReply: Int? { willSet { objectWillChange.send() } }
    /// Commands it sent to the background and hasn't heard back from, by task id (BackgroundJobs).
    @Published var backgroundJobs: [String: BackgroundJob] = [:]
    /// Its last prompt, report and edit with their times (AgentFacts).
    var facts = AgentFacts() { didSet { if facts != oldValue { store?.deskChanged() } } }
    /// The current turn began with the user's own prompt: not another agent's message, not a
    /// Sandtrout event digest, not a channel event. Naib's `user_requested` counts only in such a turn.
    var turnFromUser = true
    /// The prompt the user typed to start the current turn, while `turnFromUser`: Sandtrout Link sends
    /// Naib's message without asking only when the user wrote its text themselves.
    var userPrompt: String? { didSet { userInstructionsUsed = [] } }
    /// What the user last typed or sent to a server agent on this Mac. Its hooks run on the server,
    /// where anything can call them, so a prompt they report is no proof of the user's words.
    var saidOnMac: String?
    /// The task it was started with is the user's own text, not Naib's or a lead's.
    var launchTaskIsUsers = false
    /// This turn's prompt is the task somebody else started it with.
    var promptIsGiven = false
    /// Its helper-to-be was stopped before it was up.
    var stopWhenUp = false
    /// The turn in which its group's pause last interrupted it: a second Esc would open a menu.
    var heldTurn: Int?
    /// Helpers started on the user's own message, which counts once.
    var unaskedHelpersUsed = false
    /// Naib: the user's prompt of this turn, which no message that arrives later can change.
    var ownerTurn: OwnerTurn?
    /// Which of `userPrompt`'s `tell <peer>: …` instructions already sent a message: each sends once.
    var userInstructionsUsed: Set<Int> = []
    /// Its CLI's prompt and stop hooks report turns (a Codex with hooks on), so turns aren't
    /// guessed from work starting.
    var reportsTurnsByHook = false
    /// This turn was opened before any hook could report it (at launch, or from work starting
    /// before Codex's first hooks), so its prompt hook doesn't open another.
    var turnOpenedByGuess = false

    private(set) var surface: any SessionSurface
    /// Messages for an agent that is blocked on a prompt or mid-turn; delivered when it is free
    /// so typed text can't land in a permission dialog or interrupt the turn. Each carries an id
    /// and its sender, so the sender hears when it lands, or that it never did.
    @Published private(set) var queue: [AgentMessage] = [] { didSet { store?.messagesChanged() } }
    /// Only the owner's most recent Inspector message. A delayed receipt for an older
    /// send must never change the status on a different draft or session.
    let inspectorMessage = InspectorMessage()
    @Published private(set) var phoneHandoff: PhoneHandoff?
    var pendingMessages: [String] { queue.map(\.text) }
    /// Recent submissions awaiting a matching prompt hook. Kept in memory only.
    var recentlySubmitted: [AgentMessage] = []
    /// Which turn answers which message (TurnTracking).
    var turnLog = TurnTracker()
    /// Started by another agent: its result goes back there (SessionStore+DelegatedResult).
    var delegatedReport = DelegatedReport()
    /// The command to type once the shell shows its first prompt.
    private var pendingInput: String?
    /// The shell reported a prompt (OSC 7) and nothing was typed since, so input lands at it.
    private var shellAtPrompt = false
    private var inputGeneration = 0
    /// A label Claude Code itself should adopt via /rename at its next idle prompt, so its
    /// native SendMessage name matches the Sandtrout label.
    private var pendingNativeRename: String?
    weak var store: SessionStore?

    var label: String { spec.label }
    var isMinimized: Bool { spec.minimized == true }

    init(spec: LaunchSpec, resume: Bool, task: String? = nil) {
        self.id = spec.id
        self.kind = spec.kind
        self.isNaib = spec.naib == true
        self.isChromeHelper = spec.chromeHelperFor != nil
        let spec = Self.prepared(spec, resume: resume, task: task)
        self.spec = spec
        // Restored asleep: no terminal until something needs one.
        let sleeper = TerminalSession.startsWithoutTerminal(spec) ? SleeperSurface(frame: SleeperSurface.startFrame) : nil
        self.surface = (sleeper as (any SessionSurface)?) ?? Self.startedSurface(spec, resume: resume)
        self.surface.events = self
        sleeper?.open = { [weak self] in
            guard let self else { return nil }
            self.ensureTerminal()
            return self.hasTerminal ? self.surface : nil
        }
        guardTyping()
        self.summary = spec.summary.flatMap { $0.hasPrefix("~") || $0.count < 3 ? nil : $0 }
        if !spec.kind.isAgent { state = .running }
        if spec.asleep == true, spec.kind.isAgent {
            // Restored asleep: at most a plain shell until something wakes it.
            isAsleep = true
            state = .idle
        } else {
            scheduleInitialInput(resume: resume)
        }
        bindBrowser()
    }

    /// A cloud agent's pane is what reaches its box, and Naib has a panel of its own.
    private static func startsWithoutTerminal(_ spec: LaunchSpec) -> Bool {
        spec.asleep == true && spec.kind.isAgent && !spec.isCloud && spec.naib != true
    }

    /// False for an agent restored asleep that nothing has needed a terminal of yet.
    var hasTerminal: Bool { !(surface is SleeperSurface) }

    /// Gives an agent restored asleep its terminal, in the stand-in's place, size and focus.
    /// Does nothing when it has one.
    func ensureTerminal() {
        // Closed since, it must not start a shell; mid-move, `restart` makes the terminal.
        guard let sleeper = surface as? SleeperSurface, sleeper.open != nil, !isMoving else { return }
        sleeper.destroy()
        sleeper.events = nil
        let window = sleeper.window
        let hadFocus = window?.firstResponder === sleeper
        let terminal = TerminalSessionFactory.makeSurface(spec: spec)
        if sleeper.frame.width > 0, sleeper.frame.height > 0 { terminal.frame = sleeper.frame }
        terminal.events = self
        surface = terminal
        // Not `sessionSurfaceReplaced`: that arranges the tiles again and moves the keyboard.
        if spec.isSubagent { parkHelperSurface() } else { store?.onSurfaceChange?(self) }
        sleeper.removeFromSuperview()
        if hadFocus { window?.makeFirstResponder(terminal) }
    }

    /// A cloud pane takes typing from Sandtrout only while mosh or ssh holds it: at any other moment
    /// the text would go to something on this Mac.
    private func guardTyping() {
        guard spec.isCloud, let terminal = surface as? TerminalSurfaceView else { return }
        // Only the owner's own keys go to an agent of the service: Sandtrout hands its messages to the service.
        if isOnBrain { return terminal.acceptsTyping = { false } }
        let id = self.id
        terminal.acceptsTyping = { CloudSessions.attached(id) }
    }

    /// Whether what Sandtrout types reaches the agent: always on this Mac, only while attached on Cloud.
    var reachable: Bool { !spec.isCloud || CloudSessions.attached(id) }

    /// A browser's page is its status: the title becomes its summary, the address is persisted
    /// so it reopens there.
    private func bindBrowser() {
        guard let browser = surface as? BrowserSurfaceView else { return }
        browser.onStop = { [weak self] stop in self?.record(.note, stop.title + ": " + stop.detail) }
        browser.cloudPage?.onNote = { [weak self] in self?.record(.note, $0) }
        browser.onNavigate = { [weak self, unowned browser] url, title in
            guard let self else { return }
            // A cloud browser's own empty page says nothing of where it will reopen.
            if CloudBrowserPage.isOwn(url) || (browser.cloudPage != nil && browser.cloudPage?.tab == nil) { return }
            let address = url?.absoluteString == "about:blank" ? nil : url?.absoluteString
            if self.spec.url != address {
                self.spec.url = address
                self.store?.persist()
            }
            let summary = title.isEmpty ? address.map(abbreviateURL) : title
            if self.summary != summary { self.summary = summary }
        }
    }

    /// Keeps a browser's page tag in step with its label.
    func labelChanged() {
        (surface as? BrowserSurfaceView)?.label = label
    }

    /// Typing before the shell is ready makes the tty echo the command above the prompt. Shell
    /// integration reports the first prompt via OSC 7 (pwd); fall back to a timer without it.
    private func scheduleInitialInput(resume: Bool) {
        inputGeneration += 1
        let generation = inputGeneration
        // A relaunch passes the model again, and would otherwise undo a /model since the launch.
        if resume { spec = relaunchSpec }
        var launch = spec
        if resume, cloudMove != nil, !spec.isCloud, kind == .agy {
            launch.command = (spec.command ?? "") + " -i " + shellQuote(MoveConversation.verification)
        }
        // A cloud pane was made with its command (startedSurface): there is no shell to type into.
        pendingInput = spec.isCloud ? nil
            : AgentIntegration.initialInput(for: launch, resume: resume, task: cloudMove == nil ? spec.pendingTask : nil)
        guard pendingInput != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.inputGeneration == generation, !self.resumeAwaitsExit else { return }
            self.sendPendingInput()
        }
    }

    private func sendPendingInput() {
        guard let input = pendingInput else { return }
        pendingInput = nil
        shellAtPrompt = false
        let line = input.trimmingCharacters(in: .newlines)
        surface.sendText(line)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60)) { [weak self] in
            self?.surface.sendReturn()
        }
    }

    /// Before the agent is taken to another account: ends everything it runs and hands `body` the
    /// word once that is gone, off the main thread, so nothing still writes to its conversation.
    /// `restart()` follows, whatever came of the move.
    func endForMove(_ body: @escaping @Sendable () -> Void) {
        endSleep()
        // A launch line not typed yet has no terminal to go to any more.
        inputGeneration += 1
        pendingInput = nil
        apply(.processStarted, source: "move", force: .starting)
        isMoving = true
        // The terminal is about to lose its shell; that must not close the session.
        surface.events = nil
        guard hasTerminal else { return DispatchQueue.global(qos: .userInitiated).async(execute: body) }
        ProcessInspector.shared.takeProcesses(ofSession: id.uuidString) { processes in
            DispatchQueue.global(qos: .userInitiated).async {
                SessionReaper.stopAndWait(processes, grace: 4)
                body()
            }
        }
    }

    /// Kills the current process and starts the same spec again. Queued messages survive.
    func restart() {
        // Mid-move only the move itself starts it, at its new place.
        guard cloudMove?.holdsPane != true else { return }
        if isOnBrain { store?.restartOnBrain(self); return }
        isMoving = false
        cameAtRest = cloudMove != nil
        store?.dropAllApprovals(for: self)
        store?.helpersHeirs[id] = nil
        // Typed once the relaunched agent is ready, instead of lost with the old channel or prompt.
        requeueUnsubmitted()
        queue += store?.dropChannel(for: self) ?? []
        endSleep()
        isWaking = false
        resumeAwaitsExit = false
        pictureDue = nil
        userDraftInProgress = false
        flushScheduled = false
        shellAtPrompt = false
        surface.events = nil
        let number = portsSeen.restarted()
        destroySurface { [weak self] in
            let gone = Date()
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.portsSeen.oldProcessGone(restart: number, at: gone) }
            }
        }
        surface.removeFromSuperview()
        if kind.isAgent { spec = relaunchSpec }
        if !Self.keepsTask(spec) { spec.pendingTask = nil }
        surface = Self.startedSurface(spec, resume: true, moving: cloudMove != nil)
        surface.events = self
        bindBrowser()
        guardTyping()
        scheduleInitialInput(resume: true)
        ports = []
        boxPorts = []
        agentProcessSeen = false
        createdAt = Date()
        lastHookSentAt = 0
        // The new CLI hasn't reported yet: until it does, its trust and sign-in screens are looked for.
        lastHookAt = .distantPast
        apply(.processStarted, source: "restart", force: kind.isAgent ? .starting : .running)
        store?.recordAgentStart(self, restarted: true)
        // What was owed ended with the old process; this start is given the task again.
        if spec.pendingTask != nil { store?.oweTurn(self, for: TurnTracker.launchTask) }
        store?.sessionSurfaceReplaced(self)
    }

    /// The service gave its agent another terminal: the pane goes there. Only the window is replaced.
    func showNewBrainTerminal() {
        surface.events = nil
        destroySurface {}
        surface.removeFromSuperview()
        surface = Self.startedSurface(spec, resume: true)
        surface.events = self
        guardTyping()
        store?.sessionSurfaceReplaced(self)
    }

    /// Its CLI was replaced without `restart`: what the old one reported says nothing of the new one,
    /// and what it was asked before is no sign of work.
    func cliReplaced() {
        cameAtRest = spec.pendingTask == nil
        createdAt = Date()
        lastHookSentAt = 0
        lastHookAt = .distantPast
    }

    func terminate() {
        inputGeneration += 1
        surface.events = nil
        destroySurface()
        surface.removeFromSuperview()
    }

    // MARK: - Sleep

    /// Quits the agent CLI with its own exit command, holding its last frame on screen. The
    /// store checks it is idle at an empty prompt first.
    func fallAsleep() {
        // A message is about to be submitted: it isn't idle after all.
        guard !submitInFlight else { return }
        asleepScreen = surface.readText(lastLines: 2000)
        (surface as? TerminalSurfaceView)?.freezeFrame()
        isAsleep = true
        fellAsleepAt = Date()
        spec.asleep = true
        // The CLI holds the terminal until it quits; the shell's next prompt (OSC 7) says it has.
        shellAtPrompt = false
        sleepExitSeen = false
        record(.note, "Asleep: the maker quit to free memory; its conversation resumes on the next message")
        type(kind.adapter?.exitCommand ?? "/exit", submit: true, countsAsWork: false)
    }

    /// Resumes the conversation in the same shell, which is back at its prompt.
    func wakeUp() {
        // A pane on a server has no shell to type the resume into: it is made anew.
        if spec.isCloud { return restart() }
        ensureTerminal()
        // Woken while the CLI is still quitting (a key right after the exit command): the resume
        // waits until it has, so it is never typed into the live CLI.
        let quitting = isAsleep && !sleepExitSeen && !shellAtPrompt
        endSleep()
        isWaking = true
        record(.note, "Woke: resuming the conversation")
        resumeAwaitsExit = quitting
        scheduleInitialInput(resume: true)
        agentProcessSeen = false
        createdAt = Date()
        lastHookSentAt = 0
        apply(.processStarted, source: "wake", force: .starting)
        if shellAtPrompt { sendPendingInput() }
    }

    /// When it was told to quit, to notice a CLI that didn't.
    private(set) var fellAsleepAt: Date?
    /// The CLI quit after its exit command: its shell prompt came back, or the poll found it gone.
    /// True when restored asleep, since no CLI ran then.
    private var sleepExitSeen = true
    /// Woken before the CLI was seen to quit; the resume command is held until it has.
    private(set) var resumeAwaitsExit = false

    /// The poll found no agent CLI process while it slept or was waking.
    func cliExitSeen() {
        if isAsleep { sleepExitSeen = true }
        guard resumeAwaitsExit else { return }
        resumeAwaitsExit = false
        // A moment for the shell to draw its prompt.
        let generation = inputGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in
            guard let self, self.inputGeneration == generation else { return }
            self.sendPendingInput()
        }
    }

    /// Woken while quitting, and the CLI never did (it asked something instead): drop the resume,
    /// close what it asked and keep the live CLI, as `abortSleep` does.
    func cliStayedRunning() {
        guard resumeAwaitsExit else { return }
        resumeAwaitsExit = false
        pendingInput = nil
        inputGeneration += 1
        _ = surface.pressKey(named: "esc")
        abandonReturn()
        fellAsleepAt = nil
        record(.note, "Stayed awake: the maker didn't quit when asked")
        agentProcessSeen = true
        apply(.processStarted, source: "process", force: .idle)
    }

    /// The CLI is still running after its exit command (it asked something instead): close
    /// whatever it asked and show the live terminal again, awake.
    func abortSleep() {
        guard isAsleep else { return }
        _ = surface.pressKey(named: "esc")
        abandonReturn()
        endSleep()
        fellAsleepAt = nil
        (surface as? TerminalSurfaceView)?.thawFrame()
        record(.note, "Stayed awake: the maker didn't quit when asked")
        store?.persist()
    }

    private func endSleep() {
        isAsleep = false
        startsByItself = false
        asleepScreen = nil
        spec.asleep = nil
    }

    /// The agent is back at its prompt (or failed to start): the live terminal replaces the held
    /// frame, and what the user typed meanwhile becomes their draft.
    private func finishWaking() {
        isWaking = false
        (surface as? TerminalSurfaceView)?.thawFrame()
        deliverWakeDraft()
    }

    /// Types the draft kept while waking once the agent can take it; held while it asks something
    /// or has failed, and delivered when it next goes idle or works.
    private func deliverWakeDraft() {
        guard mayTypeWakeDraft, !wakeDraftIsDue else { return }
        // What Sandtrout tells an agent that moved comes first.
        guard !(draftFollowsQueue && state == .idle && !queue.isEmpty) else { return }
        draftFollowsQueue = false
        // A draft holds queued messages back, as one the user typed would.
        userDraftInProgress = true
        wakeDraftIsDue = true
        let terminal = surface, edits = userEdits
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(400)) { [weak self] in
            guard let self else { return }
            self.wakeDraftIsDue = false
            // The link dropped or it was restarted since: the text is kept for the next time.
            guard self.surface === terminal, self.mayTypeWakeDraft else {
                if self.surface === terminal, self.userEdits == edits { self.userDraftInProgress = false }
                // A new terminal may have been ready already, and was turned away while this was due.
                self.deliverWakeDraft()
                return
            }
            let draft = self.wakeDraft
            terminal.sendText(draft)
            self.wakeDraft = ""
            self.typedWords.note(.put(draft))
        }
    }

    private var mayTypeWakeDraft: Bool {
        !wakeDraft.isEmpty && !isAsleep && !isWaking && cloudMove == nil && reachable && (state == .idle || state == .working)
            // What was queued for it isn't back yet, and goes first.
            && store?.restoration.isUnderWay != true
    }

    /// Kept by the run of Sandtrout before this one.
    func restoreTyped(_ text: String) {
        wakeDraft = text + wakeDraft
        draftFollowsQueue = true
    }
    private var wakeDraftIsDue = false
    private var draftFollowsQueue = false

    /// The move to or from a cloud box is over, wherever that left the agent: what waited goes in.
    func endCloudMove() {
        cloudMove = nil
        cloudMoveTarget = nil
        draftFollowsQueue = !wakeDraft.isEmpty
        deliverWakeDraft()
        retryPendingMessages()
    }

    /// What the user puts in now has no agent to go to: it sleeps, wakes, or is about to be another
    /// copy at another place.
    private var keepsInput: Bool { isAsleep || isWaking || (cloudMove?.holdsKeys == true && !dialogOnScreen) }

    /// Text that is pasted, dropped or dictated meanwhile joins the typed draft. What can't be kept
    /// (a picture) is refused with a beep.
    private func keepWhileAway(_ text: String?) -> Bool {
        guard keepsInput else { return false }
        if isAsleep, cloudMove == nil { store?.wake(self) }
        guard let text, !text.isEmpty else { NSSound.beep(); return true }
        wakeDraft += text
        cloudMove?.keepsText = true
        return true
    }

    /// Keystrokes while asleep or waking: the first wakes it; printable text is kept as a draft
    /// and Return queues it as a message, so nothing reaches the bare shell.
    private func interceptWhileAsleep(_ event: NSEvent) -> Bool {
        guard keepsInput else { return false }
        if isAsleep, cloudMove == nil { store?.wake(self) }
        if !event.modifierFlags.isDisjoint(with: [.command, .control]) {
            // Control-V pastes a picture into Claude, for one.
            if cloudMove != nil { NSSound.beep() }
            return true
        }
        let chars = event.characters ?? ""
        switch chars {
        case "\r":
            if !wakeDraft.isEmpty { enqueue(outbound(wakeDraft, from: nil)) }
            wakeDraft = ""
        case "\u{7f}":
            if !wakeDraft.isEmpty { wakeDraft.removeLast() }
        default:
            // Function and arrow keys arrive as private-use characters.
            if chars.unicodeScalars.allSatisfy({ $0.value >= 0x20 && !(0xF700...0xF8FF).contains($0.value) }) {
                wakeDraft += chars
                cloudMove?.keepsText = true
            }
        }
        return true
    }

    /// Closing the terminal hangs up its shell; this also stops what it started that wouldn't
    /// hang up with it (nohup, setsid, daemons).
    /// `whenGone` runs, on another queue, once everything that ran in it has ended.
    private func destroySurface(whenGone: (@Sendable () -> Void)? = nil) {
        if !hasTerminal {
            // Nothing ran in it. Looked for all the same, another terminal closing just then
            // could be taken for this one's.
            whenGone?()
        } else if kind != .browser {
            ProcessInspector.shared.takeProcesses(ofSession: id.uuidString) { processes in
                SessionReaper.stop(processes)
                if let whenGone { SessionReaper.whenGone(processes, whenGone) }
            }
        }
        surface.destroy()
    }

    // MARK: - Status

    /// What the service says of its agent: the only way that agent's state changes here.
    func showBrainState(_ next: AgentState, since: Date?) { apply(.processStarted, source: Self.brainSource, force: next, at: since ?? Date()) }

    func apply(_ event: StatusEvent, source: String, force: AgentState? = nil, at: Date = Date()) {
        guard !isOnBrain || source == Self.brainSource else { return }
        // Asleep or being moved, the agent's process is gone on purpose; its exit is not news.
        guard !isAsleep, !isMoving else { return }
        let next = force ?? reduceState(state, kind: kind, event: event)
        guard next != state else { return }
        // Codex's hook, notify and OSC 9 all say a failed turn merely ended; its app-server said why.
        if force == nil, next == .idle, stateSource == Self.codexFailure, case .failed = state, !event.startsConversation { return }
        if !next.needsAttention { pendingRequest = nil; pendingQuestion = nil }
        expiredRequest = ExpiredRequest.reduce(expiredRequest, .stateChanged(needsAttention: next.needsAttention))
        if next == .idle || next == .exited(0) { activity = nil }
        if next != .idle { finishedUnseen = false }
        // A CLI that exited or relaunched took its subagents with it.
        if next == .starting { runningSubagents = [:] }
        if case .exited = next {
            runningSubagents = [:]
            cancelPhoneHandoff()
        }
        if source == "cloud box" { runningSubagents = [:] }
        let previous = state
        state = next
        stateSource = source
        stateChangedAt = at
        // Only a message or a prompt is a new turn (hooks report theirs themselves): Return in
        // Claude's own limit menu isn't, nor is the registry's "busy" while it starts.
        if next == .working, source == "message" || (source == "keyboard" && kind.adapter?.reportsPrompts == false) { forgetFailure() }
        if isWaking, next != .starting { finishWaking() } else if !isWaking, !wakeDraft.isEmpty { deliverWakeDraft() }
        // Without a prompt hook a turn starts when work starts from rest. Claude's turns come
        // from its UserPromptSubmit and Stop hooks instead.
        if kind.adapter?.reportsPrompts == false, !reportsTurnsByHook, next == .working, previous == .idle || previous == .starting,
           source != "approval", source != "process" {
            store?.checkpoint(self, phase: .start, prompt: lastPrompt ?? "Turn")
            turnOpenedByGuess = true
        }
        if previous.needsAttention && !next.needsAttention { flushPendingMessages() }
        if next == .idle {
            applyPendingNativeRename()
            if !pendingMessages.isEmpty { flushPendingMessages() }
        }
        store?.sessionStateChanged(self, from: previous)
    }

    /// Resume ids are typed into a shell on restore, so only id-shaped values are accepted.
    func recordAgentSessionId(_ value: String?) {
        guard let value, isSafeIdentifier(value), spec.agentSessionId != value else { return }
        let starting = spec.agentSessionId == nil
        if starting {
            // Starting Naib and choosing Phone Mode can precede the first SessionStart.
            phoneHandoff?.conversation = value
            for index in queue.indices where queue[index].destination != nil {
                queue[index].bindIfStarting(id, conversation: value)
            }
            pendingReturn?.message?.bindIfStarting(id, conversation: value)
            store?.bindChannelMessages(id, conversation: value)
        } else {
            cancelPhoneHandoff()
            phoneHandoff = nil
            recentlySubmitted.removeAll()
        }
        spec.agentSessionId = value
        // Codex and agy name a conversation once they have a prompt.
        if starting { taskTaken() }
        if !starting { settlePreviousConversation() }
        store?.persist()
    }

    /// A changed conversation cannot accept its predecessor's work, even while
    /// the pane is offline. Distinguish waiting messages from a possible paste.
    private func settlePreviousConversation() {
        if pendingReturn?.target != nil { requeueUnsubmitted() }
        store?.retireConversation(in: self)
        let stale = queue.filter { !stillAccepts($0) }
        guard !stale.isEmpty else { return }
        queue.removeAll { !stillAccepts($0) }
        for message in stale {
            store?.messageOutcome(message, to: self, .refused("the original conversation changed"))
        }
    }

    func record(_ kind: TimelineEvent.Kind, _ text: String) {
        facts.note(kind, text)
        timeline.append(TimelineEvent(date: Date(), kind: kind, text: String(text.prefix(300))))
        if timeline.count > 300 { timeline.removeFirst(timeline.count - 300) }
    }

    // MARK: - Screen checks

    /// The agent's input prompt is drawn and nothing is asked over it.
    var showsAgentPrompt: Bool { showsAgentPrompt(on: ScreenLook(surface)) }

    func showsAgentPrompt(on look: ScreenLook) -> Bool {
        guard let marker = kind.adapter?.promptMarker else { return false }
        let screen = look.text
        let prompt = screen.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix(marker) }
        return prompt && PromptScreen.menu(screen, kind: kind).isEmpty && !isDialog(screen)
    }

    /// A selection dialog (permission prompt, question, menu) is on screen.
    var dialogOnScreen: Bool { isDialog(surface.readViewport()) }

    private func isDialog(_ screen: String) -> Bool {
        // Trust and sign-in screens too: a queued message's Return there would answer them.
        return PromptScreen.hasDialog(screen, kind: kind) || PromptScreen.hasTrustDialog(screen) || PromptScreen.hasSignIn(screen, kind: kind)
            || PromptScreen.autoModeOfferKeys(screen) != nil || accountDialogIsUp(screen)
            // Claude's own menu of what to do about a limit has no wording to go by.
            || (limitStop != nil && !PromptScreen.menu(screen, kind: kind).isEmpty)
    }

    /// Claude Code and Codex ask to trust a new folder, and Codex to sign in, before any hook
    /// fires, so only the screen shows it. Polled; reads the screen only before the first hook
    /// (while starting, or in the first two minutes) and while the prompt is up.
    /// `look` is the poll's own, when it goes on to check the same screen for more.
    func checkTrustPrompt(now: Date = Date(), look: ScreenLook? = nil) {
        // Until a cloud agent's pane is attached it shows Sandtrout's own lines about its box.
        guard kind.isAgent, !isAsleep, reachable else { return }
        if spec.isCloud, attachedSince ?? .distantPast < createdAt { attachedSince = now }
        let look = look ?? ScreenLook(surface)
        watchPromptHint(look, now: now)
        noteTaskTakenOnScreen(look)
        if kind == .claude, now.timeIntervalSince(startupScreensSince) < 120, answerStartupScreen(look) { return }
        let mayShow = lastHookAt == .distantPast && (state == .starting || now.timeIntervalSince(onScreenSince) < 120)
        if kind == .claude, checkAccountDialog(look) { return }
        guard showingTrustPrompt || mayShow else { return }
        let screen = look.text
        if PromptScreen.hasSignIn(screen, kind: kind) {
            let reason = "Sign in to \(kind.displayName)"
            trustPromptSeen(true, reason: reason)
            // After the state change: `apply` drops the question whenever the wait ends.
            if showingTrustPrompt, state == .needsInput(reason), pendingQuestion == nil {
                pendingQuestion = PendingQuestion.fromScreen(screen, question: reason)
            }
        } else if kind == .claude, !PromptScreen.hasTrustDialog(screen) {
            let stuck = isStuckOnStartupScreen(screen, now: now)
            if !stuck, pendingQuestion?.selectsByNumber == true { pendingQuestion = nil }
            trustPromptSeen(stuck, reason: Self.startupScreenReason)
            if stuck, pendingQuestion == nil, !PromptScreen.menu(screen).isEmpty {
                pendingQuestion = PendingQuestion.fromScreen(screen, question: Self.startupScreenReason)
            }
        } else {
            if pendingQuestion?.selectsByNumber == true { pendingQuestion = nil }
            let trust = PromptScreen.hasTrustDialog(screen)
            trustPromptSeen(trust)
            if trust, showingTrustPrompt { store?.trustPromptShown(self) }
        }
    }

    /// Since 2.1.339 Claude asks before a conversation goes on under another account than it began
    /// on, with "Exit" selected. That is the user's to answer, so it shows on the card; nothing is
    /// typed at it. Looked for while startup screens may come, whatever the hooks said. True while
    /// it is up.
    private func checkAccountDialog(_ look: ScreenLook) -> Bool {
        guard showingTrustPrompt || Date().timeIntervalSince(startupScreensSince) < 120 else { return false }
        let screen = look.text
        guard accountDialogIsUp(screen) else { return false }
        trustPromptSeen(true, reason: Self.accountReason)
        if state == .needsInput(Self.accountReason), pendingQuestion == nil, !PromptScreen.menu(screen).isEmpty {
            pendingQuestion = PendingQuestion.fromScreen(screen, question: Self.accountReason)
        }
        return true
    }

    /// Only near a start, or while it is known to be up: later the words are just conversation.
    private func accountDialogIsUp(_ screen: String) -> Bool {
        guard kind == .claude, PromptScreen.hasAccountDialog(screen) else { return false }
        return state == .needsInput(Self.accountReason) || Date().timeIntervalSince(startupScreensSince) < 120
    }

    /// Claude reports SessionStart as soon as it's up. Running for a while without it, and not
    /// showing its prompt, it is on a screen Sandtrout doesn't know (first-run theme or login picker,
    /// a new notice): someone has to answer it, and nothing typed may land there meanwhile.
    private func isStuckOnStartupScreen(_ screen: String, now: Date) -> Bool {
        guard agentProcessSeen, lastHookAt == .distantPast, now.timeIntervalSince(onScreenSince) > 20,
              state == .starting || showingTrustPrompt else { return false }
        return !screen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !PromptScreen.showsClaudePrompt(screen)
    }

    private var startupScreenAnsweredAt = Date.distantPast
    /// When startup screens may still come: launch, or the trust prompt's answer, since Claude
    /// shows the development channel warning only after trust. Left 18 minutes on the trust
    /// prompt, an agent used to be past the window and stuck on the warning instead.
    private var startupScreensSince: Date { max(onScreenSince, trustAnsweredAt) }
    private var trustAnsweredAt = Date.distantPast
    /// When the CLI's screen could first be seen: at launch, for a cloud agent once its box was
    /// ready, which can take minutes.
    private var onScreenSince: Date { max(createdAt, attachedSince ?? .distantPast) }
    /// The pane's first attach since `createdAt`; later ones show a conversation, not a start.
    private var attachedSince: Date?

    static let windowCutText = "Window disconnected. The maker goes on, and Sandtrout keeps trying."

    /// One that comes back within seconds isn't worth a word, and neither is one that never was up.
    func noteWindow(isAttached: Bool, now: Date) {
        if isAttached { wasAttached = true }
        let isGone = !isAttached && !isAsleep && wasAttached
        windowCutSince = isGone ? windowCutSince ?? now : nil
        let isCut = windowCutSince.map { now.timeIntervalSince($0) >= 10 } ?? false
        if isWindowCut != isCut { isWindowCut = isCut }
    }

    /// Screens Claude shows at startup because of how Sandtrout launched it, answered the way the
    /// launch already decided; left up, they block sessions started from the phone. They can come
    /// after SessionStart, so this runs for the first two minutes whatever the hooks said. True
    /// while one is on screen.
    private func answerStartupScreen(_ look: ScreenLook) -> Bool {
        // Its screen shows words from web pages, and those must never press a key.
        guard !isChromeHelper else { return false }
        let screen = look.text
        let keys: [String]
        let note: String
        if PromptScreen.hasDevChannelWarning(screen) {
            // Sandtrout passed --dangerously-load-development-channels itself (channels on).
            keys = ["enter"]
            note = "Accepted Claude's development channel warning"
        } else if let decline = PromptScreen.autoModeOfferKeys(screen) {
            // Launched skipping permissions, Claude offers to make auto mode the default with
            // "Yes" preselected: a stray Return would change the user's settings. Keep what they chose.
            keys = decline
            note = "Kept bypass permissions (declined Claude's auto mode offer)"
        } else {
            return false
        }
        guard Date().timeIntervalSince(startupScreenAnsweredAt) > 2 else { return true }
        startupScreenAnsweredAt = Date()
        keys.forEach { _ = surface.pressKey(named: $0) }
        record(.note, note)
        return true
    }

    /// The state source of a turn Codex's app-server reported failed.
    nonisolated static let codexFailure = "codex app-server failure"
    nonisolated static let trustReason = "Trust this folder?"
    nonisolated static let startupScreenReason = "Claude is showing a startup screen"
    nonisolated static let accountReason = "This conversation began on another account. Continue it here?"

    /// Waits only the user can answer: trusting a folder, signing in, carrying a conversation to
    /// another account, a screen Sandtrout doesn't know.
    static func isUsersOwn(_ reason: String) -> Bool {
        reason == trustReason || reason.hasPrefix("Sign in to ") || reason == startupScreenReason || reason == accountReason
    }

    func trustPromptSeen(_ onScreen: Bool, reason: String = TerminalSession.trustReason) {
        if onScreen, state != .needsInput(reason), !state.needsAttention || showingTrustPrompt {
            apply(.processStarted, source: "trust prompt", force: .needsInput(reason))
        } else if !onScreen, showingTrustPrompt {
            trustAnsweredAt = Date()
            // SessionStart may have come while it showed (and kept "needs you"); otherwise the
            // normal start flow takes it from here.
            apply(.processStarted, source: "trust answered", force: lastHookAt == .distantPast ? .starting : .idle)
        }
    }

    private var showingTrustPrompt: Bool {
        guard stateSource == "trust prompt", case .needsInput(let reason) = state else { return false }
        return Self.isUsersOwn(reason)
    }

    /// The user typed into this terminal since their last submit. Screen text can't separate a
    /// draft from Claude's dimmed prompt suggestion, so keystrokes decide.
    private(set) var userDraftInProgress = false {
        didSet { if !userDraftInProgress { typedWords = TypedWords() } }
    }
    /// Their own words in Naib's prompt. Only these can be a yes to what Naib asked (NaibConsent).
    private var typedWords = TypedWords()
    /// Naib's screen as it was before the key that is being sent, which can change it.
    private var screenBeforeKey: String?
    /// When `screenBeforeKey` was read, while it is known to show no menu and no dialog.
    private var noMenuSince: Date?
    /// How long that look serves the keys typed after it.
    private static let noMenuLasts: TimeInterval = 1
    /// When Return sent something from Naib's prompt that the user hadn't put there, such as the
    /// CLI's suggestion or an older prompt; and whether it may wait behind a turn.
    private var sentNoWords: (at: Date, waits: Bool)?
    /// Until when a pasted picture may still be on its way into the prompt.
    private var pictureDue: Date?
    private static let pictureTakes: TimeInterval = 5

    /// The agent's input box holds nothing the user is in the middle of typing. Deleting a draft
    /// with Backspace leaves the keystroke flag set, so a prompt line drawn blank also counts as empty;
    /// a dimmed suggestion isn't blank, so it still holds messages back.
    var inputIsEmpty: Bool {
        // A picture isn't in the prompt yet when it has just been pasted.
        if let pictureDue, Date() < pictureDue { return false }
        return !userDraftInProgress || (kind.isAgent && PromptScreen.promptLineIsBlank(surface.readViewport(), kind: kind))
    }

    /// Called on each poll: delivers queued messages once the agent is free.
    func retryPendingMessages() {
        // Also what the user typed while there was no agent to take it, if its box couldn't be reached since.
        if !isAsleep, !isWaking, !wakeDraft.isEmpty { deliverWakeDraft() }
        guard !queue.isEmpty, kind.isAgent else { return }
        noticeStaleQueued()
        if cloudMove != nil { return }
        if isAsleep { store?.wake(self); return }
        guard nextToLand != nil, !isWaking else { return }
        flushPendingMessages()
    }

    /// At its prompt between turns. Queued messages wait for this: not mid-turn, not before the
    /// agent CLI is running (they'd run as shell commands), not after it exited. Codex stays
    /// "starting" until its first turn, so a running CLI counts as ready once its prompt is drawn.
    var atRest: Bool {
        if isAsleep || isMoving || cloudMove != nil || !reachable { return false }
        switch state {
        case .idle, .failed: return true
        // Claude reports SessionStart once up; before that, a running CLI may still be on a
        // startup screen a typed Return would answer, unless its prompt is what's drawn. A hook
        // from before a restart says nothing about the CLI that is starting now.
        case .starting:
            guard agentProcessSeen else { return false }
            guard kind == .claude else { return showsAgentPrompt }
            return lastHookAt > createdAt || PromptScreen.showsClaudePrompt(surface.readViewport())
        default: return false
        }
    }

    // MARK: - Prompts (keystroke fallback)

    /// Answers a prompt by pressing its numbered option. Used when no PermissionRequest hook is
    /// waiting (Codex, or prompts that aren't permission requests). Re-reads the screen first so
    /// a stale "needs you" can never become stray keystrokes.
    func answerPromptByKeys(_ answer: PromptAnswer) -> Result<String, PromptError> {
        guard kind.isAgent, state.needsAttention else { return .failure(.notWaiting(label)) }
        guard reachable else { return .failure(.noPromptOnScreen(label)) }
        let screen = surface.readViewport()
        guard let keys = PromptScreen.keys(for: answer, screen: screen, kind: kind) else {
            return .failure(.noPromptOnScreen(label))
        }
        keys.forEach { _ = surface.pressKey(named: $0) }
        record(.approval, answer == .deny ? "Denied in Sandtrout" : "Approved in Sandtrout")
        apply(.userSubmitted, source: "approval", force: answer == .deny ? .idle : .working)
        return .success(answer == .deny ? "denied" : "approved")
    }

    /// Picks option `index` of the single-select question on screen by pressing the arrow keys and
    /// enter (or, for a menu read off the screen, its number). Re-reads the screen first, like
    /// `answerPromptByKeys`, so nothing stray is typed.
    func answerQuestionByKeys(option index: Int) -> Result<String, PromptError> {
        guard kind.isAgent, state.needsAttention else { return .failure(.notWaiting(label)) }
        guard let question = pendingQuestion, question.mode == .options, question.items[0].options.indices.contains(index) else {
            return .failure(.noPromptOnScreen(label))
        }
        let screen = surface.readViewport()
        let first = String(question.items[0].options[0].label.prefix(12))
        guard screen.contains(first) else { return .failure(.noPromptOnScreen(label)) }
        let keys = question.selectsByNumber ? PromptScreen.keys(toOption: index + 1, screen: screen, kind: kind)
            : question.keysToPick(option: index)
        keys.forEach { _ = surface.pressKey(named: $0) }
        record(.approval, "Answered \(question.items[0].options[index].label) in Sandtrout")
        pendingQuestion = nil
        // A screen menu (signing in) comes before the CLI is up: back to starting, where the
        // screen is still watched, rather than working.
        apply(.userSubmitted, source: "approval", force: question.selectsByNumber ? .starting : .working)
        return .success(question.items[0].options[index].label)
    }

    /// Signs a signed-out Codex in with a device code, for someone away from this Mac: picks
    /// "Sign in with Device Code" on its sign-in screen, then waits for the link and one-time code
    /// to show and passes them on.
    func signInWithDeviceCode(completion: @escaping (Result<String, PromptError>) -> Void) {
        guard kind == .codex, !isAsleep else { return completion(.failure(.noPromptOnScreen(label))) }
        let screen = surface.readViewport()
        guard PromptScreen.hasSignIn(screen, kind: kind),
              let option = PromptScreen.options(screen).first(where: { $0.text.lowercased().contains("device code") }) else {
            return completion(.failure(.noPromptOnScreen(label)))
        }
        PromptScreen.keys(toOption: option.number, screen: screen, kind: kind).forEach { _ = surface.pressKey(named: $0) }
        record(.note, "Signing in with a device code from Sandtrout")
        pendingQuestion = nil
        apply(.userSubmitted, source: "approval", force: .starting)
        waitForDeviceCode(attemptsLeft: 30, completion: completion)
    }

    /// Polls the screen every half second, up to 15 seconds, for the device-code link and code.
    private func waitForDeviceCode(attemptsLeft: Int, completion: @escaping (Result<String, PromptError>) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
            guard let self else { return completion(.failure(.signIn("the session closed before a code appeared"))) }
            let screen = self.surface.readViewport()
            if let found = PromptScreen.deviceCode(in: screen) {
                return completion(.success("Open \(found.url) and enter code \(found.code)"))
            }
            if let message = PromptScreen.signInFailure(in: screen) { return completion(.failure(.signIn(message))) }
            guard attemptsLeft > 1 else {
                return completion(.failure(.signIn("no device code showed on @\(self.label)'s screen; open it to sign in")))
            }
            self.waitForDeviceCode(attemptsLeft: attemptsLeft - 1, completion: completion)
        }
    }

    enum PromptError: Error, CustomStringConvertible {
        case notWaiting(String), noPromptOnScreen(String), noAlwaysOption, signIn(String), ownersOnly(String)
        var description: String {
            switch self {
            case .notWaiting(let label): return "@\(label) isn't waiting on a prompt"
            case .noPromptOnScreen(let label): return "couldn't find the prompt on @\(label)'s screen; open it to answer"
            case .noAlwaysOption: return "this prompt has no \"don't ask again\" option"
            case .signIn(let message): return "sign-in failed: \(message)"
            case .ownersOnly(let label): return "@\(label) runs on the server: only the user answers it, on its card or in its terminal"
            }
        }
    }

    // MARK: - Naming

    func syncNativeName() {
        guard kind == .claude else { return }
        pendingNativeRename = label
        if state == .idle { applyPendingNativeRename() }
    }

    /// Typed only at an idle, empty prompt so it never lands in the user's half-written message.
    private func applyPendingNativeRename() {
        guard let name = pendingNativeRename, kind == .claude, state == .idle, !isAsleep else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in
            guard let self, self.state == .idle, !self.submitInFlight, self.inputIsEmpty, !self.dialogOnScreen else { return }
            self.pendingNativeRename = nil
            self.type("/rename \(name)", submit: true, countsAsWork: false)
        }
    }

    /// Only one request may own this terminal's next Remote Control command.
    /// The queue remains visible, but the command is never restored as a message.
    func openRemoteControl(forMode: Bool = false, retry: Bool = false) {
        guard kind == .claude, !isChromeHelper else { return }
        if let prior = phoneHandoff, prior.conversation == spec.agentSessionId {
            if prior.phase.inFlight { return }
            if !retry, prior.phase == .submitted || prior.phase == .interrupted { return }
        }
        cancelPhoneHandoff()
        var message = AgentMessage(text: "/remote-control", from: nil)
        message.destination = .init(terminal: id, conversation: spec.agentSessionId)
        phoneHandoff = PhoneHandoff(messageID: message.id, conversation: spec.agentSessionId, forMode: forMode)
        guard !isExitedProcess, phoneTargetMatches else {
            phoneHandoff?.phase = .unavailable
            return
        }
        if queue.isEmpty && canOpenOnPhone {
            land(message)
        } else {
            enqueue(message)
            if isAsleep { store?.wake(self) }
        }
    }

    func isPhoneRequest(_ message: AgentMessage) -> Bool {
        phoneHandoff?.messageID == message.id
    }

    var phoneTargetMatches: Bool {
        guard let request = phoneHandoff, request.conversation == spec.agentSessionId else { return false }
        if let store, !store.sessions.contains(where: { $0 === self }) { return false }
        return !request.forMode || (isNaib && store?.naib === self && store?.isPhoneModeOn == true)
    }

    private var canOpenOnPhone: Bool {
        atRest && !isWaking && !submitInFlight && inputIsEmpty && remotePromptIsFree
    }

    func cancelPhoneHandoff(onlyForMode: Bool = false) {
        guard let request = phoneHandoff, !onlyForMode || request.forMode, request.phase.inFlight else { return }
        if pendingReturn?.message?.id == request.messageID {
            // Leave the text for inspection. Never send Return or erase a user's intervening edit.
            pendingReturn = nil
            noteDraft(true)
            phoneHandoff?.phase = .interrupted
        } else {
            queue.removeAll { $0.id == request.messageID }
            phoneHandoff?.phase = .cancelled
        }
    }

    func phoneCommandSubmitted(_ message: AgentMessage) {
        if isPhoneRequest(message) { phoneHandoff?.phase = .submitted }
    }

    /// Opens the CLI's own model picker, at an empty prompt; false when it isn't at one.
    func openModelPicker() -> Bool {
        guard atRest, showsAgentPrompt, inputIsEmpty else { return false }
        type("/model", submit: true, countsAsWork: false)
        return true
    }

    /// Starts a fresh conversation in the same agent (Claude's /clear, Codex's /new). Typed only
    /// at rest with an empty prompt; false when it couldn't be.
    func startFreshConversation() -> Bool {
        guard kind.isAgent, atRest, !submitInFlight, inputIsEmpty, !dialogOnScreen else { return false }
        guard let command = kind.adapter?.newConversationCommand else { return false }
        type(command, submit: true, countsAsWork: false)
        usage.contextPercent = nil
        usage.contextTokens = nil
        return true
    }

    // MARK: - Messaging

    /// `post`, for callers that only pass the words on. `sender` is the label of the agent it is
    /// from, looked up now: from here on the message follows that terminal, not its label.
    func deliver(_ text: String, submit: Bool = true, from sender: String?) -> String {
        post(text, submit: submit, from: sender.map { store?.sender(labeled: $0) ?? MessageSender(id: nil, label: $0) }).reply
    }

    /// Pin a remote send to the actual conversation, never to the selected card or its label.
    private func outbound(_ text: String, from sender: MessageSender?) -> AgentMessage {
        var message = AgentMessage(text: text, from: sender)
        let source = sender?.id.flatMap { senderID in store?.sessions.first { $0.id == senderID } }
        if remotelyControlled || source?.remotelyControlled == true || store?.isPhoneModeOn == true {
            message.destination = .init(terminal: id, conversation: spec.agentSessionId)
        }
        return message
    }

    private var remotelyControlled: Bool {
        if spec.isCloud || isNaib { return true }
        guard let phase = phoneHandoff?.phase else { return false }
        return phase != .cancelled && phase != .unavailable
    }

    func stillAccepts(_ message: AgentMessage) -> Bool {
        guard let destination = message.destination else { return true }
        if let store, !store.sessions.contains(where: { $0 === self }) { return false }
        return destination.terminal == id && (destination.conversation == nil || destination.conversation == spec.agentSessionId)
    }

    /// Types `text` into the terminal and submits it. For agents, text never lands in a dialog
    /// or a half-typed prompt: it waits until the agent is at an empty prompt. The result says
    /// whether Sandtrout took the message; what becomes of it later reaches its sender as a receipt.
    @discardableResult
    func post(_ text: String, submit: Bool = true, from sender: MessageSender?, steer: Bool = false) -> Delivery {
        var message = outbound(text, from: sender)
        if isOnBrain, submit {
            store?.noteSent(message, to: self, .queued)
            let delivery = store?.sendToBrain(message, to: self, now: steer) ?? Delivery(id: message.id, outcome: .refused("no window"), reply: "not sent")
            if delivery.outcome.failure != nil { store?.logMessage(message, to: self, delivery.outcome) }
            return delivery
        }
        if isOnBrain { return Delivery(id: message.id, outcome: .refused("only the owner can type there"), reply: "not sent: only the user can type into @\(label) without sending") }
        if !submit { message.insertOnly = true }
        message.steers = submit && (steer || sender != nil) && (state == .working || state.needsAttention)
        store?.noteSent(message, to: self, .queued)
        let delivery = accept(message, submit: submit)
        // Refused, the caller hears it from the result itself: no receipt on top.
        if delivery.outcome.failure != nil { store?.logMessage(message, to: self, delivery.outcome) }
        if delivery.outcome != .delivered { store?.sentMessages.update(message.id, delivery.outcome) }
        return delivery
    }

    /// Puts `message` on its way: into the queue, the channel or the prompt. A message whose
    /// channel failed comes through here again, with the id its sender knows.
    func accept(_ message: AgentMessage, submit: Bool = true) -> Delivery {
        func refused(_ why: String, _ reply: String) -> Delivery { Delivery(id: message.id, outcome: .refused(why), reply: reply) }
        guard stillAccepts(message) else { return refused("the conversation changed", "Not sent. Reopen the original conversation.") }
        if kind == .browser {
            return refused("@\(label) is a browser", "@\(label) is a browser; use the browser tools (pageId for @\(label)) to act on it")
        }
        // The CLI is gone and a shell holds the terminal: typed text would run as a command there.
        if kind.isAgent, case .exited = state {
            return refused("@\(label) has exited", "not delivered: @\(label) has exited; restart it first")
        }
        if cloudMove != nil { return queued(message, "is moving to another machine; it gets the message once it is there") }
        if kind.isAgent, isAsleep || isWaking {
            defer { if isAsleep { store?.wake(self) } }
            return queued(message, "was asleep; it wakes with the same conversation and gets the message once ready")
        }
        if submit, let store, store.pushViaChannel(message, to: self) {
            if let sender = message.sender { record(.message, "Message from @\(sender)") }
            let confirms = store.channelConfirms(self)
            let handedOver = !confirms && store.channelInbox[id]?.contains { $0.id == message.id } != true
            if message.destination != nil && confirms {
                return Delivery(id: message.id, outcome: .channelUnconfirmed,
                                reply: "Waiting for confirmation from @\(label) (message \(message.id)).")
            }
            return Delivery(id: message.id, outcome: handedOver ? .delivered : .channelUnconfirmed,
                            reply: (confirms ? "sent to @" : "delivered to @") + "\(label) (channel)")
        }
        if !reachable {
            return queued(message, "is offline. It gets the message when it reconnects")
        }
        if waitsForCloudPrompt { return queued(message, "is waiting for its terminal prompt") }
        if kind.isAgent && (state.needsAttention || dialogOnScreen || !inputIsEmpty) {
            return queued(message, "is busy at a prompt; it gets the message as soon as that clears")
        }
        // Typed into a CLI that hasn't drawn its prompt yet, a message is lost; typed before the
        // previous one's Return, two messages merge into one.
        if kind.isAgent, state == .starting || submitInFlight {
            return queued(message, state == .starting ? "is starting; it gets the message once it's ready"
                : "is receiving another message and will take this one when the prompt is free")
        }
        // At rest with messages still queued, this one goes after them, not ahead. So does one for
        // the running turn, behind those a dialog held back.
        if kind.isAgent, submit, nextToLand != nil {
            defer { flushPendingMessages() }
            return queued(message, "gets it after the \(queue.count) before it")
        }
        guard type(message.text, submit: submit, message: message) else {
            return queued(message, "lost its connection before typing. It gets the message on reconnect")
        }
        if let sender = message.sender { record(.message, "Message from @\(sender)") }
        return Delivery(id: message.id, outcome: .delivered, reply: "delivered to @\(label)")
    }

    func sendInspectorMessage(now: Bool) -> Bool {
        guard let sent = sendFollowUp(inspectorMessage.draft, now: now) else { return false }
        inspectorMessage.track(sent, typing: pendingReturn?.message?.id == sent.id)
        if sent.accepted { store?.messagesChanged() }
        return sent.accepted
    }

    /// Check the screen only at click time. Esc over a menu or half-typed prompt
    /// would dismiss the user's input instead of interrupting work.
    func requestTurnStop() -> Bool {
        guard kind.isAgent, cloudMoveTarget == nil, !isMoving, !submitInFlight, inputIsEmpty else { return false }
        return stopSubagent().ok
    }

    /// Sends a follow-up. While the agent is mid-turn it waits in the queue and goes out when the
    /// turn ends; `now` types it straight in (Claude reads it as steering the current turn).
    func send(_ text: String, now: Bool) -> String { sendFollowUp(text, now: now)?.reply ?? "" }

    /// `send` with its outcome, for a caller that must keep the text when it isn't taken. Nil when
    /// there was nothing to send.
    func sendFollowUp(_ text: String, now: Bool) -> Delivery? {
        let text = sanitizeMessage(text)
        guard !text.isEmpty else { return nil }
        if spec.isCloud { heardFromUser(text) }
        return now ? post(text, from: nil, steer: true) : postLater(text, from: nil)
    }

    private func heardFromUser(_ text: String?) {
        saidOnMac = text
        unaskedHelpersUsed = false
    }

    /// The user wrote the task it starts with, in the new agent form.
    func startedByUser(with task: String) {
        launchTaskIsUsers = true
        if spec.isCloud { heardFromUser(task) }
    }

    /// Whether `prompt` is what somebody else started it with. That text looks like the user's: it
    /// names no sender. `takesTask`: its CLI hadn't taken the task before.
    func isGivenTask(_ prompt: String?, takesTask: Bool) -> Bool {
        guard !launchTaskIsUsers else { return false }
        guard !takesTask, let prompt, let task = spec.memory?.task, !task.isEmpty else { return takesTask }
        return prompt.contains(task)
    }

    /// How many helpers the user's own message for this turn asks for; nil when it asks for none,
    /// was used already, or can't be told apart from an agent's.
    var helpersUserAskedFor: Int? {
        guard !unaskedHelpersUsed, spec.isCloud || !promptIsGiven, !spec.isSubagent, spec.delegatedBy == nil, let said = spec.isCloud ? saidOnMac : turnFromUser ? userPrompt : nil else { return nil }
        return OwnerAskedHelpers.count(in: said)
    }

    /// Sends `text` without steering the current turn: mid-turn it waits for the turn to end.
    @discardableResult
    func postLater(_ text: String, from sender: MessageSender?) -> Delivery {
        guard kind.isAgent, !isOnBrain, state == .working || state == .starting else { return post(text, from: sender) }
        let message = outbound(text, from: sender)
        store?.noteSent(message, to: self, .queued)
        enqueue(message)
        return Delivery(id: message.id, outcome: .queued, reply: "queued")
    }

    /// Types exactly what a person at the keyboard would, straight in: no queueing behind a dialog
    /// or a draft, no "Message from" framing. For Naib answering a free-text field or a menu.
    @discardableResult
    func typeAsUser(_ text: String, submit: Bool, target: TerminalInputTarget? = nil) -> Bool {
        guard !isOnBrain else { return false }
        if cloudMove != nil, target == nil { return post(text, submit: submit, from: nil).accepted }
        guard let target = target ?? inputTarget else { return false }
        // A dialog that is up is what they are answering. Never delay an answer
        // until some later dialog or a replacement terminal is on screen.
        let answering = state.needsAttention || dialogOnScreen
        guard !submitInFlight || (answering && submit) else { return false }
        return type(text, submit: submit, countsAsWork: submit && !dialogOnScreen,
                    answersDialog: answering, direct: target)
    }

    func removeQueued(at index: Int) {
        guard queue.indices.contains(index) else { return }
        if isPhoneRequest(queue[index]) { return cancelPhoneHandoff() }
        let message = queue.remove(at: index)
        if message.from == nil { saidOnMac = nil }
        store?.messageOutcome(message, to: self, .dropped("the user removed it from the queue"))
    }

    /// Sends a queued message right away instead of waiting for the turn to end.
    func sendQueuedNow(at index: Int) {
        guard queue.indices.contains(index), reachable, cloudMove == nil, atRest || state == .working, !submitInFlight, !dialogOnScreen, inputIsEmpty else { return }
        if waitsForCloudPrompt || (isPhoneRequest(queue[index]) && !canOpenOnPhone) { return }
        var message = queue.remove(at: index)
        message.steers = state == .working
        land(message)
    }

    /// How long a message may wait before its sender is told it is still queued, and why. The message
    /// itself is kept: the target may be in a long build, and dropping it would lose the work.
    static let staleQueuedMessage: TimeInterval = 2 * 60

    private func enqueue(_ message: AgentMessage) {
        queue.append(message)
        noteBlock()
    }

    /// Its sender heard why it waits, and so hears again when it lands.
    func markNoticed(_ id: String, _ why: MessageWait) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[index].staleNoticed = true
        if why != .working { queue[index].blockNoticed = true }
        queue[index].toldWaiting = queue[index].from != nil
    }

    /// The user takes a queued message of their own back to change it. False when the draft they
    /// are writing would be lost, or the message isn't theirs.
    @discardableResult
    func editQueued(at index: Int) -> Bool {
        guard mayEditQueued(at: index) else { return false }
        let message = queue.remove(at: index)
        saidOnMac = nil
        store?.messageOutcome(message, to: self, .dropped("the user took it back to edit it"))
        inspectorMessage.draft = message.text
        return true
    }

    func mayEditQueued(at index: Int) -> Bool {
        queue.indices.contains(index) && queue[index].from == nil && !isPhoneRequest(queue[index]) && inspectorMessage.draft.isEmpty
    }

    /// Sends what was refused, because the conversation changed, to the conversation that is open now.
    @discardableResult
    func resendInterrupted(_ id: String) -> Bool {
        guard let message = inspectorMessage.interrupted, message.id == id, inspectorMessage.interruptedFailure != nil,
              let sent = sendFollowUp(message.text, now: false), sent.accepted else { return false }
        inspectorMessage.dismissInterrupted(id)
        inspectorMessage.track(sent, typing: pendingReturn?.message?.id == sent.id, keepsDraft: true)
        store?.messagesChanged()
        return true
    }

    /// Queues `message` and says what send_message tells the sender: plainly not delivered yet, and
    /// that it will hear.
    private func queued(_ message: AgentMessage, _ reason: String) -> Delivery {
        var message = message
        message.toldWaiting = message.from != nil
        enqueue(message)
        let reply = message.from == nil ? "queued: @\(label) " + reason
            : "Queued (message \(message.id)): NOT delivered yet; @\(label) \(reason). You'll be told when it lands, or if it can't."
        return Delivery(id: message.id, outcome: .queued, reply: reply)
    }

    private func land(_ message: AgentMessage) {
        guard stillAccepts(message) else {
            store?.messageOutcome(message, to: self, .refused("the original conversation changed"))
            return
        }
        if isPhoneRequest(message) {
            guard phoneTargetMatches else {
                phoneHandoff?.phase = .unavailable
                return
            }
            guard canOpenOnPhone else { return requeueFront(message) }
            phoneHandoff?.phase = .sending
        }
        let counts = !isPhoneRequest(message) && message.text != "/remote-control"
        guard type(message.text, submit: message.insertOnly != true, countsAsWork: counts, message: message) else {
            if isPhoneRequest(message) { phoneHandoff?.phase = .queued }
            return requeueFront(message)
        }
        if let sender = message.sender { record(.message, "Message from @\(sender)") }
    }

    /// The attach loop can be up while SSH is still drawing its connection screen.
    private var waitsForCloudPrompt: Bool { spec.isCloud && kind.isAgent && !remotePromptIsFree }

    /// A draft already present in tmux may have been typed on a different device.
    /// Local keystroke tracking alone cannot tell us the remote prompt is empty.
    var remotePromptIsFree: Bool {
        let look = ScreenLook(surface)
        return showsAgentPrompt(on: look) && (PromptScreen.inputIsEmpty(look.text, kind: kind)
            || PromptScreen.promptLineIsBlank(look.text, kind: kind) || showsLearnedHint(look.text))
    }

    /// At rest use queue order. Mid-turn only release immediate sends held for a safe prompt.
    private var nextToLand: Int? {
        guard !queue.isEmpty, !waitsForCloudPrompt else { return nil }
        if atRest {
            guard let first = queue.first else { return nil }
            if isPhoneRequest(first), !canOpenOnPhone { return nil }
            return 0
        }
        guard state == .working, !isAsleep, !isWaking, !isMoving, cloudMove == nil, reachable else { return nil }
        return queue.firstIndex(where: \.steers)
    }

    /// Messages saved by the run of Sandtrout before this one.
    func restoreQueue(_ messages: [AgentMessage]) { queue = messages + queue }

    /// Takes out what is still queued, or the part of it that `matches`, for when the terminal
    /// closes or its agent exits.
    func takeQueue(where matches: (AgentMessage) -> Bool = { _ in true }) -> [AgentMessage] {
        requeueUnsubmitted()
        let taken = queue.filter(matches)
        if !taken.isEmpty { queue.removeAll(where: matches) }
        return taken
    }

    /// One flush in flight at a time: two landing together (the idle transition and the poll)
    /// would both type before the first one's Return, merging two messages into one.
    private var flushScheduled = false

    private func flushPendingMessages() {
        guard !queue.isEmpty, !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(400)) { [weak self] in
            self?.flushScheduled = false
            // One message per turn: the rest wait for the agent to finish the one just sent.
            // Not inside another message's paste-to-Return window: the two would merge.
            guard let self, !self.submitInFlight, let next = self.nextToLand, !self.dialogOnScreen,
                  self.inputIsEmpty else { return }
            self.land(self.queue.remove(at: next))
            if !self.queue.isEmpty { self.flushPendingMessages() }
        }
    }

    /// The last prompt Sandtrout typed, used to title Codex checkpoints.
    private var lastPrompt: String?

    /// Looks for what a freshly started CLI draws in its empty prompt (PromptHints).
    var promptHintWatch: PromptHintWatch?
    var ownPromptHint: String?
    /// Since when something other than the agent's own work keeps queued messages out.
    var blockedSince: Date?

    /// Typed and not submitted yet (TerminalSession+Submit).
    var pendingReturn: PendingReturn? {
        didSet { if oldValue?.message?.id != pendingReturn?.message?.id { store?.messagesChanged() } }
    }
    /// Between a message's paste and its Return.
    var submitInFlight: Bool { pendingReturn != nil }
    /// Counts the user's keystrokes here, to notice typing between a paste and its Return.
    private(set) var userEdits = 0

    @discardableResult
    private func type(_ text: String, submit: Bool, countsAsWork: Bool = true, answersDialog: Bool = false,
                      message: AgentMessage? = nil, direct: TerminalInputTarget? = nil) -> Bool {
        let pin = kind.isAgent && message != nil && (spec.isCloud || message?.destination != nil)
        let target = direct ?? (pin ? inputTarget : nil)
        if let direct, inputTarget != direct { return false }
        guard reachable, !pin || target != nil else { return false }
        if let pending = pendingReturn {
            // A shell runs one line after the other.
            if !kind.isAgent {
                pressReturn(pending)
            } else if answersDialog, submit, let target {
                answerOverHeld(text, target: target)
                return true
            } else if target != nil {
                return false
            } else {
                // Two texts in one prompt would go out as one.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    self?.type(text, submit: submit, countsAsWork: countsAsWork, answersDialog: answersDialog, message: message)
                }
                return true
            }
        }
        if submit, countsAsWork { lastPrompt = summarize(text) ?? text }
        // A message ending in "@name" leaves Claude Code's mention picker open, and the picker
        // takes the Return; a trailing space closes it.
        let text = submit && kind.isAgent && text.range(of: #"@[^\s@]+$"#, options: .regularExpression) != nil ? text + " " : text
        surface.sendText(text)
        guard submit else {
            if kind.isAgent { noteDraft(true) }
            if let message { store?.messageOutcome(message, to: self, .delivered, via: "typed, not submitted") }
            return true
        }
        if countsAsWork, let message { store?.oweTurn(self, for: message.id) }
        submitTyped(PendingReturn(message: message, text: text, countsAsWork: countsAsWork, answersDialog: answersDialog,
                                  userEdits: userEdits, target: target))
        return true
    }

    /// Back at the front of the queue: it was typed, but never submitted, and is gone from the prompt.
    func requeueFront(_ message: AgentMessage) {
        turnLog.forgive(message.id)
        queue.insert(message, at: 0)
    }

    /// Whether the prompt holds unsent text, as Sandtrout's own Return or a command left in it decides.
    func noteDraft(_ inProgress: Bool) { userDraftInProgress = inProgress }

    /// Lets the queue go again after a typed message went or came back.
    func resumeQueue() { flushPendingMessages() }

    func info() -> SessionInfo {
        SessionInfo(
            id: id.uuidString, label: label, kind: kind.rawValue, state: isAsleep ? "asleep" : silence == nil ? state.key : "unknown",
            stateDetail: silence.map { "was \(state.key), \($0.sentence())" } ?? state.detail, summary: agentStatus ?? summary, title: title.isEmpty ? nil : title,
            // Where its files are: for an agent in a worktree of its own, not the main checkout.
            cwd: abbreviateHome(spec.workPath), command: spec.command, ports: ports, unread: unread,
            agentSessionId: spec.agentSessionId, labelSource: (spec.labelSource ?? .user).rawValue,
            activity: activity, project: git?.project, branch: git?.branch,
            naib: isNaib ? true : nil, conflicts: conflictsByLabel, asleep: isAsleep ? true : nil,
            delegation: delegation?.shortScope, detached: isDetached ? true : nil,
            subagents: runningSubagents.isEmpty ? nil : runningSubagents.count,
            place: !kind.isAgent ? nil : spec.isCloud ? "server" : "mac", changes: serverWorkText())
    }
}

// MARK: - Surface events

extension TerminalSession: TerminalSurfaceEvents {
    func surfaceTitleChanged(_ title: String) {
        if spec.cloudLoginScript != nil {
            let marker = "tako-login-\(id.uuidString)"
            if title == marker + "-ok" || title == marker + "-failed" {
                store?.finishMoveLogin(id, signedIn: title == marker + "-ok")
            }
            return
        }
        let cleaned = cleanTitle(title)
        // Titles that are just a path (shells, Claude at rest) or the label say nothing new.
        let meaningless = cleaned.contains("/") || cleaned.hasPrefix("~") || cleaned.lowercased() == label
            || cleaned.lowercased() == kind.rawValue || cleaned.count < 3
        let next = meaningless ? "" : cleaned
        guard next != self.title else { return }
        self.title = next
        if kind.isAgent, summary == nil, !next.isEmpty { summary = next }
    }

    func surfacePwdChanged(_ pwd: String) {
        shellAtPrompt = true
        // The shell's prompt is back, so the CLI told to quit has.
        if isAsleep { sleepExitSeen = true }
        resumeAwaitsExit = false
        if pendingInput != nil { sendPendingInput() }
        guard !pwd.isEmpty, let url = URL(string: pwd), url.isFileURL || pwd.hasPrefix("/") else { return }
        let path = url.isFileURL ? url.path : pwd
        if kind == .shell, spec.cwd != path {
            spec.cwd = path
            store?.persist()
        }
    }

    func surfaceNotification(title: String, body: String) {
        // Codex behind its app-server notifies of the approval Sandtrout is already holding and showing.
        if hasHookApproval { return }
        apply(.terminalNotification(title: title, body: body), source: "osc9")
        if kind == .codex, !body.isEmpty { summary = summarize(body) }
        // agy's notices name only itself; the tool call its hook reported says what it asks.
        let shown = kind == .agy && AgyAdapter.waitsOnUser(body) ? pendingRequest.map { "Wants to run \($0)" } ?? body : body
        store?.sessionWantsAttention(self, title: title.isEmpty ? "@\(label)" : title, body: shown)
    }

    func surfaceBell() {
        // agy rings along with each OSC 9 notification, which already says what it wants.
        if kind == .agy { return }
        store?.sessionWantsAttention(self, title: "@\(label)", body: "Bell")
    }

    func surfaceChildExited(code: Int) {
        // Only the window on it ended.
        guard !isOnBrain else { return }
        if spec.cloudLoginScript != nil { store?.finishMoveLogin(id, signedIn: false) }
        apply(.childExited(code), source: "process")
    }

    /// OSC 9;4 progress isn't shown anywhere yet.
    func surfaceProgress(active: Bool, percent: Int) {}

    /// A server's command returning means the server stopped; non-zero means it crashed.
    func surfaceCommandFinished(exitCode: Int) {
        guard kind == .server, state == .running else { return }
        apply(.childExited(exitCode), source: "shell integration")
    }

    func surfaceRequestedClose() {
        store?.close(self)
    }

    func surfaceProcessClosed(processAlive: Bool) {
        guard !isOnBrain else { return }
        // The shell exited (e.g. the user typed `exit`): the terminal closes, as in Terminal.app.
        apply(.childExited(0), source: "process")
        store?.close(self)
    }

    func surfaceFocused() {
        if unread { unread = false }
        store?.sessionFocused(self)
    }

    func surfaceUserSubmitted() {
        // Typed while Naib works, a prompt may join its turn without a hook reporting it.
        if isNaib { noteSentToNaib() }
        if spec.isCloud { heardFromUser(typedWords.whole) }
        screenBeforeKey = nil
        noMenuSince = nil
        userEdits += 1
        userSubmittedPending()
        userDraftInProgress = false
        pictureDue = nil
        // Typed by the user, so the last prompt Sandtrout sent doesn't describe this turn.
        lastPrompt = nil
        apply(.userSubmitted, source: "keyboard")
    }

    func surfaceUserEdited(clearsDraft: Bool) {
        userEdits += 1
        userDraftInProgress = !clearsDraft
        // Esc or Ctrl-C: the user may have stopped Naib, and with it what they asked for.
        if clearsDraft { (pictureDue, ownerTurn) = (nil, nil) }
    }

    func surfaceUserPut(_ edit: PromptEdit) {
        guard isNaib else {
            if spec.isCloud { typedWords.note(edit) }
            return
        }
        // What is typed at a menu or a dialog answers that, and never gets to the prompt.
        if case .put = edit, noMenuSince == nil {
            if hasMenu(screenBeforeKey ?? surface.readViewport()) { return }
            if screenBeforeKey != nil { noMenuSince = Date() }
        }
        typedWords.note(edit)
    }

    func surfaceUserPastedPicture() {
        surfaceUserEdited(clearsDraft: false)
        pictureDue = Date().addingTimeInterval(Self.pictureTakes)
    }

    func surfaceSearch(total: Int?, selected: Int?, start: Bool) {
        store?.onSearchUpdate?(self, total, selected, start)
    }

    func surfaceMentionRequested() {
        store?.onMentionRequest?(self)
    }

    func surfaceInterceptsKey(_ event: NSEvent) -> Bool {
        if isNaib, !continuesTyping(event) { lookBeforeKey() }
        return interceptWhileAsleep(event)
    }

    private func lookBeforeKey() {
        noMenuSince = nil
        screenBeforeKey = isNaib ? surface.readViewport() : nil
    }

    /// One more character of a draft, just after a look that showed no menu. At rest a menu or a
    /// question only comes up by a key that isn't one of these, so the screen needn't be read again.
    /// Return, and every key while Naib works or waits on the user, still looks first.
    private func continuesTyping(_ event: NSEvent) -> Bool {
        guard state == .idle, !typedWords.isEmpty, let since = noMenuSince, stateChangedAt < since,
              Date().timeIntervalSince(since) < Self.noMenuLasts,
              event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return false }
        let characters = event.characters ?? ""
        return !characters.isEmpty && characters.unicodeScalars.allSatisfy {
            $0.value >= 0x20 && $0.value != 0x7F && !(0xF700...0xF8FF).contains($0.value)
        }
    }

    /// The user pressed Return in Naib's prompt. It counts as their words only when they put some
    /// there; the screen can only speak against it.
    private func noteSentToNaib() {
        let screen = screenBeforeKey ?? surface.readViewport()
        sentNoWords = nil
        if typedWords.isEmpty {
            if !PromptScreen.promptLineIsBlank(screen, kind: kind) { sentNoWords = (Date(), state == .working) }
        } else if !hasMenu(screen), !PromptScreen.inputIsEmpty(screen, kind: kind) { store?.userTypedToNaib() }
    }

    private func hasMenu(_ screen: String) -> Bool { PromptScreen.menu(screen, kind: kind).count > 1 || isDialog(screen) }

    /// Whether the prompt Naib's CLI has just reported is that Return's, and so no words of the user's.
    func tookNoWords(now: Date = Date()) -> Bool {
        guard let sent = sentNoWords else { return false }
        sentNoWords = nil
        return sent.waits || now.timeIntervalSince(sent.at) < 10
    }

    func surfaceTakesText(_ text: String?) -> Bool {
        lookBeforeKey()
        return keepWhileAway(text)
    }
}

@MainActor
enum TerminalSessionFactory {
    /// Set at launch; browsers offer the store's running servers on their start page.
    static weak var store: SessionStore?

    /// Tests script what is on screen and see what is typed.
    static var surfaceOverride: ((LaunchSpec) -> (any SessionSurface)?)?

    /// `command` runs in it instead of the login shell.
    static func makeSurface(spec: LaunchSpec, command: String? = nil) -> any SessionSurface {
        if let surface = surfaceOverride?(spec) { return surface }
        if spec.kind == .browser, let store {
            // `ht new browser @docs -- <address>` passes the address as the command.
            let url = spec.url.flatMap(URL.init(string:)) ?? spec.command.flatMap(resolveAddress)
            let cloudPage = spec.fenced == true ? CloudBrowserPage(session: spec.id, owner: spec.owner, url: url) : nil
            return BrowserSurfaceView(url: url, label: spec.label, store: store, cloudPage: cloudPage)
        }
        return TerminalSurfaceView(launch: AgentIntegration.surfaceLaunch(for: spec, command: command))
    }
}

/// "https://github.com/acme/api/pulls" → "github.com/acme/api/pulls".
func abbreviateURL(_ address: String) -> String {
    guard let url = URL(string: address), let host = url.host() else { return address }
    let path = url.path()
    return host + (url.port.map { ":\($0)" } ?? "") + (path == "/" ? "" : path)
}

/// Ids typed into shells: letters, digits, dash, underscore, dot. No spaces or metacharacters.
func isSafeIdentifier(_ value: String) -> Bool {
    (4...128).contains(value.count) && value.unicodeScalars.allSatisfy { safeIdentifierCharacters.contains($0) }
}

/// Built once: every hook has an id to check.
private let safeIdentifierCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))

/// Reading agent TUIs from their screen text.
enum PromptScreen {
    /// Numbered option lines like "❯ 1. Yes" or "  2. Yes, and don't ask again".
    /// The keys that pick option `number`. Claude acts on the digit itself. Codex's menus only
    /// confirm with Enter, so it walks the highlight there with the arrows first: a digit alone
    /// does nothing, and Enter alone would take whatever is highlighted.
    static func keys(toOption number: Int, screen: String, kind: SessionKind) -> [String] {
        guard kind == .codex else { return [String(number)] }
        let current = highlighted(screen) ?? 1
        let step = number > current ? "down" : "up"
        return Array(repeating: step, count: abs(number - current)) + ["enter"]
    }

    /// Whether `screen` names what `request` is about: the start of its first line, or its file.
    /// Letters and digits only, since a CLI wraps, indents and frames what it draws.
    static func shows(_ request: RequestDetail, on screen: String) -> Bool {
        func bare(_ text: String) -> String { text.filter { $0.isLetter || $0.isNumber } }
        guard let first = request.lines.first, let colon = first.range(of: ": ") else { return true }
        let subject = String(first[colon.upperBound...])
        let named = subject.contains(" ") ? subject : (subject as NSString).lastPathComponent
        let wanted = bare(named).prefix(24)
        return wanted.isEmpty || bare(screen).contains(wanted)
    }

    /// Claude's folder-trust prompt lists its choices unnumbered ("❯ No, exit" over "Yes, I trust
    /// this folder"), so the cursor is moved to the right line and Enter confirms. Never "always".
    static func trustKeys(for answer: PromptAnswer, screen: String) -> [String]? {
        guard answer != .always else { return nil }
        guard answer == .approve else { return ["esc"] }
        let lines = screen.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        // agy marks its choice with a plain ">" ("> Yes, I trust this folder").
        guard let cursor = lines.firstIndex(where: { $0.hasPrefix("❯") || $0.hasPrefix("›") })
            ?? lines.firstIndex(where: { $0.hasPrefix("> ") }) else { return nil }
        var start = cursor, end = cursor
        while start > 0, !lines[start - 1].isEmpty { start -= 1 }
        while end + 1 < lines.count, !lines[end + 1].isEmpty { end += 1 }
        let items = lines[start...end].map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "❯›> ")).lowercased() }
        guard let yes = items.firstIndex(where: { $0.hasPrefix("yes") || $0.hasPrefix("trust") }) else { return nil }
        let steps = yes - (cursor - start)
        return Array(repeating: steps > 0 ? "down" : "up", count: abs(steps)) + ["enter"]
    }

    /// The number of the menu option the cursor marker ("›", "❯" or ">") is on, if any.
    static func highlighted(_ screen: String) -> Int? {
        for raw in screen.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let marker = ["❯", "›", ">"].first(where: line.hasPrefix) else { continue }
            let rest = line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
            if let dot = rest.firstIndex(of: "."), let number = Int(rest[..<dot]), (1...9).contains(number) { return number }
        }
        return nil
    }

    static func options(_ screen: String) -> [(number: Int, text: String)] {
        screen.split(separator: "\n").compactMap { raw in
            var line = raw.trimmingCharacters(in: .whitespaces)
            for marker in ["❯", "›", ">"] where line.hasPrefix(marker) {
                line = String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
            }
            guard let dot = line.firstIndex(of: "."), let number = Int(line[..<dot]), (1...9).contains(number) else { return nil }
            return (number, String(line[line.index(after: dot)...]).trimmingCharacters(in: .whitespaces))
        }
    }

    /// The numbered menu under the selection cursor: the options counting down to 1 above it and up
    /// from it below, so a numbered list in the agent's own reply above the dialog is never mistaken
    /// for one of its choices.
    static func menu(_ screen: String, kind: SessionKind? = nil) -> [(number: Int, text: String)] {
        let cursors = cursorMarkers(kind)
        let parsed = screen.split(separator: "\n", omittingEmptySubsequences: false).map { menuLine(String($0), cursors: cursors) }
        guard let cursor = parsed.lastIndex(where: { $0?.selected == true }), let current = parsed[cursor] else { return [] }
        var items = [(number: current.number, text: current.text)]
        var expect = current.number - 1
        var index = cursor - 1
        while expect >= 1, index >= 0 {
            if let line = parsed[index] {
                guard line.number == expect else { break }
                items.insert((line.number, line.text), at: 0)
                expect -= 1
            }
            index -= 1
        }
        guard expect == 0 else { return [] }
        expect = current.number + 1
        index = cursor + 1
        while index < parsed.count {
            if let line = parsed[index] {
                guard line.number == expect else { break }
                items.append((line.number, line.text))
                expect += 1
            }
            index += 1
        }
        return items
    }

    /// The selection cursors of `kind`'s menus; Claude's and Codex's when the kind isn't known.
    static func cursorMarkers(_ kind: SessionKind?) -> [String] {
        kind?.adapter?.menuCursors ?? ["❯", "›"]
    }

    private static func menuLine(_ raw: String, cursors: [String]) -> (number: Int, text: String, selected: Bool)? {
        var line = raw.trimmingCharacters(in: .whitespaces)
        var selected = false
        if let marker = cursors.first(where: line.hasPrefix) {
            line = String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
            selected = true
        }
        guard let dot = line.firstIndex(of: "."), let number = Int(line[..<dot]), (1...99).contains(number) else { return nil }
        return (number, String(line[line.index(after: dot)...]).trimmingCharacters(in: .whitespaces), selected)
    }

    /// Claude's "Make auto mode your default permission mode?" offer: the next key toward "No, keep
    /// …", one per call so each lands before the next, then Enter once the cursor is on it.
    static func autoModeOfferKeys(_ screen: String) -> [String]? {
        guard screen.lowercased().contains("make auto mode your default permission mode") else { return nil }
        let lines = screen.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        func plain(_ line: String) -> String {
            line.trimmingCharacters(in: CharacterSet(charactersIn: "❯› ")).lowercased().replacingOccurrences(of: " ", with: "")
        }
        // The last copy on screen is the live one; Claude may leave an earlier frame above it.
        guard let no = lines.lastIndex(where: { plain($0).hasPrefix("no,keep") }),
              let yes = lines[..<no].lastIndex(where: { plain($0).hasPrefix("yes,setautomode") }) else { return nil }
        if lines[no].hasPrefix("❯") || lines[no].hasPrefix("›") { return ["enter"] }
        return lines[yes].hasPrefix("❯") || lines[yes].hasPrefix("›") ? ["down"] : nil
    }

    /// Claude's permission mode, from the footer under its prompt; nil for a mode Sandtrout has no name
    /// for (auto).
    static func claudeMode(_ screen: String) -> PermissionMode? {
        let lower = screen.lowercased()
        if lower.contains("bypass permissions on") { return .fullAccess }
        if lower.contains("accept edits on") { return .acceptEdits }
        if lower.contains("plan mode on") { return .plan }
        if lower.contains("auto mode on") { return nil }
        return .supervised
    }

    /// Claude's prompt box is drawn (not a dialog, not a startup screen), so Shift-Tab reaches it.
    static func showsClaudePrompt(_ screen: String) -> Bool {
        screen.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("❯") }
            && menu(screen).isEmpty && !hasTrustDialog(screen)
    }

    /// A live dialog draws its selection cursor on one option; an agent's reply that asks "Would you
    /// like me to…" over a numbered list has none, and must not hold messages back while it's on screen.
    static func hasDialog(_ screen: String, kind: SessionKind? = nil) -> Bool {
        let lower = screen.lowercased()
        let asks = lower.contains("do you want") || lower.contains("would you like") || lower.contains("allow command")
            || lower.contains("proceed?") || lower.contains("trust this folder") || lower.contains("enter to confirm")
            || lower.contains("press enter to continue") || lower.contains("update available")
            || AgyAdapter.dialogMarkers.contains(where: lower.contains)
        return asks && options(screen).count >= 2 && hasSelectedOption(screen, cursors: cursorMarkers(kind))
    }

    private static func hasSelectedOption(_ screen: String, cursors: [String]) -> Bool {
        screen.split(separator: "\n").contains { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard let marker = cursors.first(where: line.hasPrefix) else { return false }
            let rest = line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
            return rest.first.map { ("1"..."9").contains($0) } == true && rest.dropFirst().hasPrefix(".")
        }
    }

    /// Claude's warning for Sandtrout's own --dangerously-load-development-channels, with its default
    /// option ("I am using this for local development") selected.
    static func hasDevChannelWarning(_ screen: String) -> Bool {
        let lower = screen.lowercased()
        guard lower.contains("loading development channels"), OutsideNames.mcpServers.contains(where: { lower.contains("server:" + $0) }),
              let first = options(screen).first,
              first.number == 1, first.text.lowercased().hasPrefix("i am using this for local development") else { return false }
        // Return must land on option 1, never "Exit".
        return screen.split(separator: "\n").contains { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("❯") && trimmed.dropFirst().trimmingCharacters(in: .whitespaces).hasPrefix("1.")
        }
    }

    /// Any agent CLI's folder-trust prompt.
    static func hasTrustDialog(_ screen: String) -> Bool {
        let lower = screen.lowercased()
        return SessionKind.agentAdapters.contains { $0.trustMarkers.contains(where: lower.contains) }
    }

    /// Claude's "This session belongs to another account" question.
    static func hasAccountDialog(_ screen: String) -> Bool {
        screen.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ").contains("belongs to another account")
    }

    /// The CLI's signed-out screen.
    static func hasSignIn(_ screen: String, kind: SessionKind) -> Bool {
        let lower = screen.lowercased()
        return kind.adapter?.signInMarkers.contains(where: lower.contains) ?? false
    }

    /// The verification link and one-time code of a device-code sign-in, once both are on screen.
    /// The code is groups of 4–5 capitals or digits joined by dashes ("ABCD-1234", "ABCD-EFGHI").
    static func deviceCode(in screen: String) -> (url: String, code: String)? {
        let urls = screen.split(whereSeparator: \.isWhitespace).filter { $0.hasPrefix("https://") }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:)]}>'\"")) }
        guard let url = urls.first(where: { $0.lowercased().contains("device") }) ?? urls.first else { return nil }
        let text = screen.split(whereSeparator: \.isWhitespace).filter { !$0.contains("://") }.joined(separator: " ")
        guard let range = text.range(of: #"\b[A-Z0-9]{4,5}(-[A-Z0-9]{4,5})+\b"#, options: .regularExpression) else { return nil }
        return (url, String(text[range]))
    }

    /// Why a sign-in can't go on, when the screen says so (device-code login turned off).
    static func signInFailure(in screen: String) -> String? {
        screen.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.lowercased().contains("not enabled") }
    }

    /// The CLI's prompt line is on screen with nothing after its marker.
    static func promptLineIsBlank(_ screen: String, kind: SessionKind) -> Bool {
        let marker = kind.adapter?.promptMarker ?? "❯"
        let lines = screen.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let prompt = lines.last(where: { $0.hasPrefix(marker) }) else { return false }
        let rest = prompt.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
        // agy's empty input shows its mode as a placeholder ("Auto mode: … (shift+tab to cycle)").
        return rest.isEmpty || (kind == .agy && rest.hasSuffix("(shift+tab to cycle)")) || (kind == .codex && codexHints.contains(rest))
    }

    /// What Codex draws in an empty prompt, whole: a draft that only begins like one is a draft.
    private static let codexHints: Set<String> = [
        "Ask Codex to do anything", "Explain this codebase", "Summarize recent commits", "Implement {feature}",
        "Find and fix a bug in @filename", "Write tests for @filename", "Improve documentation in @filename",
        "Run /review on my current changes", "Use /skills to list available skills",
    ]

    /// What the prompt line holds after its marker; nil when no prompt is drawn.
    static func promptText(_ screen: String, kind: SessionKind) -> String? {
        let marker = kind.adapter?.promptMarker ?? "❯"
        let lines = screen.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.last { $0.hasPrefix(marker) }.map { $0.dropFirst(marker.count).trimmingCharacters(in: .whitespaces) }
    }

    static func inputIsEmpty(_ screen: String, kind: SessionKind) -> Bool {
        let lines = screen.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        let marker = kind.adapter?.promptMarker ?? "❯"
        guard let prompt = lines.last(where: { $0.hasPrefix(marker) }) else { return true }
        let rest = prompt.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
        // Claude shows a dim placeholder ("Try …") when empty; it can't be told from typed text
        // by characters alone, so treat the common placeholder forms as empty.
        return rest.isEmpty || rest.hasPrefix("Try \"") || rest.hasPrefix("Ask anything") || rest.hasPrefix("Implement {feature}")
            || (kind == .codex && codexHints.contains(rest))
    }

    /// Keys that choose `answer` in the dialog on screen, or nil when there is no dialog.
    static func keys(for answer: PromptAnswer, screen: String, kind: SessionKind) -> [String]? {
        // Its options are exit, sign in or continue in a copy: neither "allow" nor "deny" names one.
        if kind == .claude, hasAccountDialog(screen) { return nil }
        let options = answerable(screen, kind: kind)
        if options.isEmpty, hasTrustDialog(screen) { return trustKeys(for: answer, screen: screen) }
        guard hasDialog(screen, kind: kind) || kind.adapter?.optionsAloneMakeDialog == true, !options.isEmpty else { return nil }
        func pick(_ predicate: (String) -> Bool) -> [String]? {
            options.first { predicate($0.text.lowercased()) }.map { keys(toOption: $0.number, screen: screen, kind: kind) }
        }
        switch answer {
        case .approve:
            // "Yes, proceed" for a command; "Trust and continue" for Codex's folder prompt.
            return pick { ($0.hasPrefix("yes") || $0.hasPrefix("trust")) && !$0.contains("don't ask") && !$0.contains("always") && !$0.contains("auto") }
        case .always:
            return pick(isAlways)
        case .deny:
            return pick { $0.hasPrefix("no") } ?? ["esc"]
        }
    }

    /// Only the block under the cursor: a "1. …" line in the agent's reply above the dialog must
    /// never be what "deny" presses. Codex menus drawn without a cursor fall back to every line.
    private static func answerable(_ screen: String, kind: SessionKind) -> [(number: Int, text: String)] {
        let underCursor = menu(screen, kind: kind)
        return underCursor.isEmpty && kind.adapter?.optionsAloneMakeDialog == true ? options(screen) : underCursor
    }

    private static func isAlways(_ option: String) -> Bool { option.contains("don't ask again") || option.contains("always") }

    /// The option "always" picks, as the CLI words it.
    static func alwaysOption(_ screen: String, kind: SessionKind) -> String? {
        answerable(screen, kind: kind).first { isAlways($0.text.lowercased()) }?.text
    }
}
