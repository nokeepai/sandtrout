import AppKit
import Combine
import Foundation

enum BrainStatus: Equatable, Sendable {
    case off
    case noServer
    case connecting
    case notInstalled
    case notRunning
    case connected(version: String?)
    case lost(why: String, lastHeard: Date?)
    /// Sandtrout doesn't try again by itself. `needsNewToken`: a new sign-in would help.
    case refused(why: String, needsNewToken: Bool)
}

/// The app's window on `trout-server`, the service that looks after agents on the owner's server
/// (docs/server-brain.md). The default: new agents start there, and the app shows what it says
/// (SessionStore+Brain). While the setting is off this runs no ssh, writes no file and sets no timer.
///
/// An answer to a request needs a `BrainOwnerClick`, which only the buttons on a request can make:
/// no agent, Naib, Phone Mode or banner can answer one.
@MainActor
final class BrainService: ObservableObject {
    static let shared = BrainService(outbox: BrainOutbox(file: ControlPaths.supportDirectory.appendingPathComponent("server-outbox.json")))
    static let settingKey = "serverServiceIsOn"
    /// The capability with which the service says it can run Naib.
    static let naibCapability = "organizer"
    /// With this it takes a message with the name of the agent that wrote it, and puts that in front.
    static let writerCapability = "message_writer"

    /// The ways out of this Mac, so that tests have none.
    struct Doors {
        /// Nil without a server.
        var hostID: @Sendable () -> String?
        var run: @Sendable (String) async throws -> BoxCommandResult
        var dial: @MainActor (@escaping @MainActor (BrainLinkEvent) -> Void) throws -> BrainConnection
        var sleep: @Sendable (Double) async -> Void
        /// Finds a project's folder on the server, or copies it there first (BrainFolder).
        var folder: @Sendable ([String: String]) async throws -> BoxCommandResult = { _ in throw BoxError.command("no server") }

        static let ssh = Doors(
            hostID: { DedicatedHost.configured()?.id },
            run: { command in
                let provider = DedicatedProvider()
                return try await provider.run(provider.target().id, command: command, env: [:], stdin: nil, timeoutSeconds: 30)
            },
            dial: { onEvent in
                let provider = DedicatedProvider()
                let ssh = try provider.ssh(to: provider.target(), remote: "/bin/sh -c " + shellQuote(BrainInstall.connect), tunnelTo: Bridge.port)
                return try BrainPipe(ssh, onEvent: onEvent)
            },
            sleep: { try? await Task.sleep(for: .seconds($0)) },
            folder: { names in
                let provider = DedicatedProvider()
                // A first copy of a large project takes minutes.
                return try await provider.run(provider.target().id, command: BrainFolder.script, env: names, stdin: nil, timeoutSeconds: 900)
            })
    }

    @Published private(set) var status = BrainStatus.off
    @Published private(set) var isOn: Bool
    @Published private(set) var naibPlace: NaibPlace
    @Published private(set) var session = BrainSession()
    /// What became of the last thing the owner did, when it needs saying.
    @Published private(set) var notice: String?
    /// The agent whose request `notice` is about, so that it shows on that card even with no request left.
    private(set) var noticeAgent: String?
    /// Requests the owner said yes to, until it is known that they worked or the owner has read that
    /// they didn't, each with the service's memory it belongs to: a new memory counts from one again.
    /// Kept over a restart: the end can come while Sandtrout is closed.
    @Published private(set) var yeses: [String]

    /// Requests nobody was told about yet, each once.
    var onRequests: ([BrainApproval]) -> Void = { _ in }
    /// Requests that were open and are settled, and whether none is left: their banners can go.
    var onSettled: ([String], _ isLast: Bool) -> Void = { _, _ in }

    /// Something of the above may have changed.
    var onChange: () -> Void = {}

    let doors: Doors
    private let defaults: UserDefaults
    private let now: () -> Date
    private var connection: BrainConnection?
    /// Counts starts and stops, so that whatever belongs to an earlier one does nothing.
    private var turn = 0
    private var attempt = 0
    private var retry: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    /// The token of the open connection, to take it out of any text about it.
    private var token: String?
    private(set) var lastHeard: Date?
    /// The server's end of the open connection's tunnel to this Mac's bridge. Nil without one.
    private(set) var tunnelPort: Int?
    /// Which connection is open, so that what belongs to one isn't taken for another's.
    var connectionNumber: Int? { connection == nil ? nil : turn }
    private var adding: Task<TokenResult, Never>?
    private var wakeObserver: NSObjectProtocol?
    private var told: Set<String> = []
    private var openIDs: Set<String> = []
    /// Who waits for the answer to a command.
    private var askers: [String: CheckedContinuation<BrainSession.Answer, Never>] = [:]
    private var readers: [Int: CheckedContinuation<BrainReading, Never>] = [:]

    /// Messages without an answer, also from before Sandtrout quit.
    private var outbox: BrainOutbox
    /// Messages that aren't sent again, with their text.
    var onLostMessage: (_ text: String, _ why: String, _ mayHaveArrived: Bool) -> Void = { _, _, _ in }

    private enum TokenResult: Sendable { case token(String), failed(BrainStatus) }

    init(doors: Doors = .ssh, defaults: UserDefaults = .standard, outbox: BrainOutbox = BrainOutbox(), now: @escaping () -> Date = { Date() }) {
        self.outbox = outbox
        self.doors = doors
        self.defaults = defaults
        self.now = now
        isOn = defaults.object(forKey: Self.settingKey) as? Bool ?? true
        yeses = defaults.stringArray(forKey: Self.yesesKey) ?? []
        naibPlace = NaibPlace.saved(in: defaults)
    }

    // MARK: - The setting

    /// At launch, once the store follows it. Starts nothing while the setting is off.
    func startIfOn(notifier: AttentionNotifier) {
        onRequests = { [weak notifier] in notifier?.postServerRequests($0) }
        onSettled = { [weak notifier] ids, isLast in
            notifier?.clearServerRequests(ids)
            if isLast { notifier?.clearServerSummary() }
        }
        if isOn { start() }
    }

    func setOn(_ on: Bool) {
        guard on != isOn || (on && status == .off) else { return }
        isOn = on
        defaults.set(on, forKey: Self.settingKey)
        if on { start() } else { stop(isQuitting: false) }
    }

    /// The setting went off, or Sandtrout quits.
    func stop(isQuitting: Bool = true) {
        guard status != .off else { return }
        hangUp()
        turn += 1
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        forgetCommands(keepsMessages: isQuitting)
        (notice, lastHeard) = (nil, nil)
        status = .off
        settle(except: [])
        onChange()
    }

    /// A new conversation: whoever waits for an answer from the old one gets none.
    /// What they are told is unknown isn't sent behind their back, unless Sandtrout quits: then nobody
    /// can write it again before the next run sends it.
    private func forgetCommands(keepsMessages: Bool = false) {
        session = BrainSession()
        let waiting = askers
        askers = [:]
        if !keepsMessages { waiting.keys.forEach { outbox.remove($0) } }
        waiting.values.forEach { $0.resume(returning: .unknown) }
    }

    /// Commands without an answer go again with their own ids, and whoever asked gets the real answer.
    func tryAgain() {
        guard isOn else { return }
        if session.state.epoch == nil { start() } else { dialAgain() }
    }

    /// The owner asks for a new token: the service no longer takes the one in the Keychain.
    func signInAgain() {
        guard isOn, case .refused(_, needsNewToken: true) = status else { return }
        hangUp()
        turn += 1
        status = .connecting
        let current = turn, hostID = doors.hostID
        Task { [weak self] in
            await Task.detached {
                if let host = hostID() { try? Vault.remove(BrainInstall.keychainService(host: host)) }
            }.value
            guard let self, self.turn == current else { return }
            self.start()
        }
    }

    private func start() {
        hangUp()
        attempt = 0
        forgetCommands()
        notice = nil
        status = .connecting
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.wokeUp() }
            }
        }
        connect()
    }

    /// After a sleep the old connection is usually dead, and ssh takes most of a minute to notice.
    private func wokeUp() {
        if case .refused = status { return }
        guard isOn, status != .off else { return }
        dialAgain()
    }

    private func dialAgain() {
        hangUp()
        (attempt, notice, status) = (0, nil, .connecting)
        connect()
        onChange()
    }

    /// The service knows a repeated request by its window. From a new window it would be done twice.
    private func becameNewWindow() {
        forgetCommands()
        outbox.takeAll().forEach { onLostMessage($0.text, "Sandtrout had to sign in to the service again before an answer came.", true) }
    }

    private func hangUp() {
        connection?.close()
        connection = nil
        let given = session.closed()
        given.forEach { askers.removeValue(forKey: $0.id)?.resume(returning: .unknown) }
        let waiting = readers.values
        readers = [:]
        waiting.forEach { $0.resume(returning: .unreachable) }
        retry?.cancel()
        deadline?.cancel()
        (retry, deadline, token, tunnelPort) = (nil, nil, nil, nil)
    }

    // MARK: - Connecting

    private func connect() {
        turn += 1
        let current = turn, hostID = doors.hostID
        Task { [weak self] in
            let host = await Task.detached { hostID() }.value
            guard let self, self.turn == current else { return }
            guard let host else {
                self.status = .noServer
                return self.onChange()
            }
            let found = await self.findToken(host: host)
            guard self.turn == current else { return }
            switch found {
            case .token(let token): self.dial(token)
            case .failed(let status): self.failed(status)
            }
        }
    }

    private func dial(_ token: String) {
        let current = turn
        do {
            connection = try doors.dial { [weak self] event in
                guard let self, self.turn == current else { return }
                self.took(event)
            }
        } catch {
            return failed(.lost(why: "ssh didn't start on this Mac", lastHeard: lastHeard))
        }
        self.token = token
        perform(session.opened(token: token))
        let sleep = doors.sleep
        deadline = Task { [weak self] in
            await sleep(45)
            guard !Task.isCancelled, let self, self.turn == current, !self.session.isLive else { return }
            self.failed(.lost(why: "the service didn't answer in time", lastHeard: self.lastHeard))
        }
    }

    /// Hangs up, says why, and dials again later unless only the owner can help.
    private func failed(_ status: BrainStatus) {
        hangUp()
        turn += 1
        self.status = status
        attempt += 1
        defer { onChange() }
        let delay: Double
        switch status {
        case .lost: delay = Double(min(30, 1 << min(attempt - 1, 5)))
        // Quick at first: it may only be starting again.
        case .notRunning: delay = Double(min(60, 1 << min(attempt - 1, 6)))
        // Installing it takes a person, so there is no hurry.
        case .notInstalled: delay = 300
        case .off, .noServer, .connecting, .connected, .refused: return
        }
        let current = turn, sleep = doors.sleep
        retry = Task { [weak self] in
            await sleep(delay)
            guard !Task.isCancelled, let self, self.turn == current else { return }
            self.connect()
        }
    }

    // MARK: - The token

    /// From the Keychain, or a new one from the server the first time.
    private func findToken(host: String) async -> TokenResult {
        // A start may still be adding this window for a setting that went off and on again.
        if let adding { return await adding.value }
        let service = BrainInstall.keychainService(host: host)
        let (known, exists) = await Task.detached { () -> (String?, Bool) in
            let known = Vault.read(service)
            return (known, known != nil || Vault.has(service))
        }.value
        if let known { return .token(known) }
        if exists { return .failed(.refused(why: "The Keychain didn't give Sandtrout its sign-in to the service. Allow it and try again.", needsNewToken: false)) }
        if let adding { return await adding.value }
        let run = doors.run
        // Not cancelled by the setting: a token that was made and not kept would block the next try.
        let task = Task.detached { await Self.addWindow(service: service, run: run) }
        adding = task
        let result = await task.value
        adding = nil
        if case .token = result { becameNewWindow() }
        return result
    }

    nonisolated private static func addWindow(service: String, run: @Sendable (String) async throws -> BoxCommandResult) async -> TokenResult {
        let result: BoxCommandResult
        do { result = try await run(BrainInstall.addWindow) } catch {
            return .failed(.lost(why: LinkProblem.withoutAddresses(BoxText.printable("\(error)")), lastHeard: nil))
        }
        guard result.succeeded else {
            switch BrainInstall.trouble(code: result.exitCode, errors: result.stderr) {
            case .missing: return .failed(.notInstalled)
            case .notRunning: return .failed(.notRunning)
            case .nameTaken: return .failed(.refused(why: BrainWords.nameTaken, needsNewToken: false))
            case .other: return .failed(.lost(why: "the service didn't add this Mac", lastHeard: nil))
            }
        }
        // Says nothing of what was printed: the token is in it.
        guard let token = BrainInstall.token(in: result.stdout) else {
            return .failed(.lost(why: "the service's answer made no sense", lastHeard: nil))
        }
        do { try Vault.save(token, service: service) } catch {
            // Nobody has this token now, and its name would be taken at the next try.
            _ = try? await run(BrainInstall.removeWindow)
            return .failed(.refused(why: "\(error)", needsNewToken: false))
        }
        return .token(token)
    }

    // MARK: - What the service says

    private func took(_ event: BrainLinkEvent) {
        switch event {
        case .lines(let lines):
            lastHeard = now()
            let current = turn
            for line in lines {
                perform(session.received(line))
                // One of them ended the connection.
                guard turn == current else { return }
            }
            if session.isLive, connection != nil {
                attempt = 0
                deadline?.cancel()
                let connected = BrainStatus.connected(version: session.serverVersion)
                if status != connected {
                    status = connected
                    sendWaiting()
                }
            }
            tellRequests()
            followYeses()
            onChange()
        case .tunnel(let port):
            tunnelPort = port
            onChange()
        case .unreadable(let why):
            session.lostTrack()
            failed(.lost(why: why, lastHeard: lastHeard))
        case .ended(let code, let errors):
            switch BrainInstall.trouble(code: code, errors: errors) {
            case .missing: failed(.notInstalled)
            case .notRunning: failed(.notRunning)
            // The program on the server ended without a word when the service stopped.
            case .nameTaken, .other:
                let why = code == 255 || !errors.isEmpty ? LinkProblem.words(scrub(errors)) : "the service closed the connection"
                failed(.lost(why: why, lastHeard: lastHeard))
            }
        }
    }

    private func perform(_ outputs: [BrainSession.Output]) {
        for output in outputs {
            switch output {
            case .send(let line): connection?.write(line)
            case .answered(let command, let answer): answered(command, answer)
            case .read(let number, let reading): readers.removeValue(forKey: number)?.resume(returning: reading)
            case .stop(let stop): return ended(stop)
            }
        }
    }

    private func ended(_ stop: BrainSession.Stop) {
        switch stop {
        case .retry(let why): failed(.lost(why: scrub(why), lastHeard: lastHeard))
        case .refused(let refusal):
            failed(.refused(why: scrub(BrainWords.refused(refusal)), needsNewToken: refusal.code == "unauthorized"))
        case .wrongProtocol(let server): failed(.refused(why: BrainWords.wrongProtocol(server: server), needsNewToken: false))
        }
    }

    /// What an earlier run or connection left unanswered goes again, with its own id: the service
    /// does nothing twice.
    private func sendWaiting() {
        guard let epoch = session.state.epoch else { return }
        outbox.takeForeign(to: epoch).forEach { onLostMessage($0.text, "The memory of the service on your server was replaced before an answer came.", true) }
        for entry in outbox.entries {
            // Nil when it is on its way already.
            if let outputs = session.submit(entry.command) { perform(outputs) }
        }
    }

    private func answered(_ command: BrainCommand, _ answer: BrainSession.Answer) {
        // Unknown: the memory it was for is gone, and the asker is told.
        outbox.remove(command.id)
        if let asker = askers.removeValue(forKey: command.id) {
            // Its agent is shown as soon as the asker goes on.
            return asker.resume(returning: answer)
        }
        // Written before Sandtrout was opened, so nobody waits for this answer.
        if case .refused(let why) = answer, let text = BrainOutbox.Entry(command, epoch: session.state.epoch)?.text {
            return onLostMessage(text, "The service said no: " + scrub(BrainWords.clean(why)), false)
        }
        if let approval = command.approval {
            noticeAgent = session.state.approvals[approval]?.agentID
            // It wasn't taken as a yes, so nothing will come of it.
            if answer != .done { forgetYes(approval) }
        }
        switch answer {
        case .done, .started, .sent, .gave, .closedKeepingWork, .noRepository: notice = nil
        case .alreadyAnswered(let approval): notice = BrainWords.settled(approval)
        case .refused(let why): notice = "The service said no: " + scrub(BrainWords.clean(why))
        case .unknown: notice = "The service's memory was replaced before it answered. Look at what is there now before you try again."
        }
    }

    /// The service never repeats the token. If it ever does, it goes no further.
    private func scrub(_ text: String) -> String {
        token.map { text.replacingOccurrences(of: $0, with: "…") } ?? text
    }

    private func tellRequests() {
        guard let epoch = session.state.epoch else { return }
        let open = session.openApprovals
        let news = open.filter { !told.contains(epoch + "/" + $0.id) }
        told.formUnion(news.map { epoch + "/" + $0.id })
        settle(except: Set(open.map(\.id)))
        if !news.isEmpty { onRequests(news) }
    }

    private func settle(except open: Set<String>) {
        let gone = openIDs.subtracting(open)
        openIDs = open
        if !gone.isEmpty { onSettled(gone.sorted(), open.isEmpty) }
    }

    // MARK: - After a yes

    static let yesesKey = "brainYeses"

    /// What a yes of the owner led to and they should hear of, for one agent or all.
    func troubles(of agent: String? = nil) -> [BrainApproval] {
        yeses.compactMap(yes).filter { (agent == nil || $0.agentID == agent) && BrainWords.trouble($0) != nil }
    }

    func dismiss(_ trouble: BrainApproval) { forgetYes(trouble.id) }

    private func yesKey(_ id: String) -> String { (session.state.epoch ?? "") + "/" + id }
    private func yes(_ key: String) -> BrainApproval? { session.state.approvals.values.first { yesKey($0.id) == key } }
    private func forgetYes(_ id: String) { setYeses(yeses.filter { $0 != yesKey(id) }) }

    private func followYeses() {
        guard session.isLive else { return }
        let kept = yeses.filter { key in
            guard let approval = yes(key) else { return false }
            switch approval.state {
            case .pending, .withdrawn: return true
            case .allowed: return approval.action?.outcome != "done"
            case .denied, .expired, .unknown: return false
            }
        }
        if kept != yeses { setYeses(kept) }
    }

    private func setYeses(_ ids: [String]) {
        yeses = ids
        defaults.set(ids, forKey: Self.yesesKey)
    }

    // MARK: - What the owner does

    /// Whether it was taken. It goes once, however often the link drops.
    func send(_ text: String, to target: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        return submit(BrainCommand(.message(to: target, text: text)))
    }

    /// `shown` is the request as it was on screen: if it changed since, the owner looks again first.
    func answer(_ shown: BrainApproval, _ decision: BrainApproval.Decision, terms: BrainTerms = BrainTerms(), click: BrainOwnerClick) {
        noticeAgent = shown.agentID
        guard session.openApprovals.contains(shown) else {
            notice = "That request changed or was settled. Nothing was answered."
            return
        }
        let isSent = submit(BrainCommand(.answer(approval: shown.id, decision, terms: terms)))
        noticeAgent = shown.agentID
        if isSent, decision == .allow, shown.action != nil { setYeses(yeses.filter { $0 != yesKey(shown.id) } + [yesKey(shown.id)]) }
    }

    /// Does it and waits for the answer, also over a dropped link. Nil: not connected, so nothing was sent.
    func ask(_ kind: BrainCommand.Kind) async -> BrainSession.Answer? {
        let command = BrainCommand(kind)
        guard let outputs = session.submit(command) else { return nil }
        keep(command)
        return await withCheckedContinuation { asker in
            askers[command.id] = asker
            perform(outputs)
        }
    }

    /// Asks once. Nothing is kept: without a connection, or when it ends first, whoever asked asks again.
    func read(_ question: BrainRead) async -> BrainReading {
        guard connection != nil, let (number, output) = session.read(question) else { return .unreachable }
        return await withCheckedContinuation { reader in
            readers[number] = reader
            perform([output])
        }
    }

    /// For this connection only (BrainSession.tell).
    func tell(_ method: String, _ params: [String: BrainJSON]) { session.tell(method, params).map { perform([$0]) } }

    private func submit(_ command: BrainCommand) -> Bool {
        (notice, noticeAgent) = (nil, nil)
        guard let outputs = session.submit(command) else {
            notice = "The service isn't connected, so nothing was sent."
            return false
        }
        keep(command)
        perform(outputs)
        return true
    }

    private func keep(_ command: BrainCommand) {
        if let entry = BrainOutbox.Entry(command, epoch: session.state.epoch) { outbox.add(entry) }
    }

    // MARK: - Naib

    var canMoveNaib: Bool { session.isLive && session.capabilities.contains(Self.naibCapability) }

    /// Only the steps of the move change it (SessionStore+NaibServer).
    func setNaibPlace(_ place: NaibPlace) {
        naibPlace = place
        defaults.set(place.rawValue, forKey: NaibPlace.key)
        onChange()
    }

    /// Naib is back on this Mac, but the server's plan is still there, and perhaps its Naib too: both
    /// have to end as soon as it can be reached.
    var owesNaibEnd: Bool {
        get { defaults.bool(forKey: "sumiEndIsOwed") }
        set { defaults.set(newValue, forKey: "sumiEndIsOwed") }
    }

    /// The same plan is still on the server, where it may go on. Until that is settled it starts nothing here.
    var naibPlanRests: Bool {
        get { Self.naibPlanRests(in: defaults) }
        set { defaults.set(newValue, forKey: "sumiPlanRests") }
    }

    static func naibPlanRests(in defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: "sumiPlanRests") }

    /// A Naib ran on this Mac when the move began, so one runs again if it is cut off.
    var naibRanHere: Bool {
        get { defaults.bool(forKey: "sumiRanHere") }
        set { defaults.set(newValue, forKey: "sumiRanHere") }
    }

    /// Which folder on the server each of this Mac's became when Naib moved, for the way back.
    var naibFolders: [String: String] {
        get { defaults.dictionary(forKey: "sumiFolders") as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: "sumiFolders") }
    }
}

/// Where the one Naib is. On the server also while that can't be reached: a second one never starts here.
enum NaibPlace: String {
    case mac, moving, server
    static let key = "sumiPlace"

    static func saved(in defaults: UserDefaults = .standard) -> NaibPlace {
        defaults.string(forKey: key).flatMap(NaibPlace.init(rawValue:)) ?? .mac
    }
}
