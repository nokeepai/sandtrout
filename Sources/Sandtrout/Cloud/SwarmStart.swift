import Foundation

/// Where start_agent may be told to run a helper; left out, the project's setting decides.
enum HelperPlace: String {
    case mac, cloud

    static func read(_ name: String?) -> Result<HelperPlace?, DelegationError> {
        guard let name, !name.isEmpty else { return .success(nil) }
        guard let place = HelperPlace(rawValue: name) else { return .failure(DelegationError("where must be mac or cloud")) }
        return .success(place)
    }

    /// `LaunchSpec.cloud` for it: nil until the project's setting is looked up.
    static func isCloud(_ place: HelperPlace?) -> Bool? { place.map { $0 == .cloud } }
}

/// The numbers in the question about cloud helpers, as the user last set them.
@MainActor
final class SwarmOffer {
    var terms: SwarmTerms
    let mostBoxes: Int
    /// 0 when nothing is billed; the question then has no dollars to set.
    let mostDollars: Double
    let isMetered: Bool
    /// How many starts wait for the answer, and whether it has been acted on.
    fileprivate(set) var waiting = 0
    fileprivate var isOpened = false

    init(_ terms: SwarmTerms, mostBoxes: Int, mostDollars: Double?) {
        self.mostBoxes = max(1, mostBoxes)
        self.mostDollars = mostDollars.map { max(SwarmTerms.leastDollars, $0) } ?? 0
        isMetered = mostDollars != nil
        self.terms = terms.within(boxes: mostBoxes, dollars: mostDollars)
    }

    /// What a yes covers, whatever the question's controls were set to.
    fileprivate var agreed: SwarmTerms { terms.within(boxes: mostBoxes, dollars: isMetered ? mostDollars : nil) }
}

/// An agent's start_agent call, as far as asking the user and placing the helper needs it.
@MainActor
struct HelperStart {
    var parent: TerminalSession
    var title: String
    var place: String
    var task: String
    var folder: String
    /// Names the exact request, as in `askToStartAgent`.
    var key: String
    var call: String?
    var whereTo: HelperPlace?
    /// How many the agent says its task needs in all.
    var helpers: Int?
    var localTerms: LocalHelperTerms?
    var kind: SessionKind?
    /// All its task needs, by kind.
    var kinds: HelperKinds?
    /// The group it leads, by name, and what that may cost before Sandtrout pauses it.
    var group: (name: String, limit: Double)?

    var isFromBox: Bool { parent.spec.isCloud }
    var wanted: Int { kinds?.total ?? helpers ?? 1 }

    /// "Group #search. Sandtrout pauses it at $20.00 and asks you."
    var groupLine: String? {
        group.map { "Ring #\($0.name). Sandtrout pauses it when its helpers have cost \(CloudSettings.dollars($0.limit)), and asks you." }
    }
}

extension SessionStore {
    /// Who chooses the box of each helper.
    nonisolated(unsafe) static var boxPlacing: BoxPlacing = ProjectBoxPlacing()
    /// Agents a running box takes in Phone Mode without anyone's yes: nobody is there to give it.
    static let unaskedOnBox = 5
    /// How long helpers the user asked for can still be changed or stopped before they start.
    nonisolated(unsafe) static var changeTime: TimeInterval = 8
    static let startsByItself = "You asked for helpers, so this starts by itself in a few seconds. Change the number to decide yourself, or don't allow it."

    /// A local yes never pays for a box.
    func askToStartHelper(_ ask: HelperStart, reply: @escaping @MainActor (ControlResponse) -> Void,
                          start: @escaping @MainActor (StartPermit, @escaping (ControlResponse) -> Void) -> Void) {
        let start = sayingWhatStays(ask, start)
        if ask.whereTo == .mac {
            guard !ask.isFromBox else { return reply(.failure("makers on a cloud box start no helpers on the user's Mac")) }
            return askForLocalHelpers(ask, reply: reply, start: start)
        }
        CloudStart.look(ask.folder, asked: ask.whereTo == .cloud || ask.isFromBox) { [self] cloud in
            guard let cloud else {
                return askForLocalHelpers(ask, reply: reply, start: start)
            }
            startInCloud(ask, cloud, reply: reply, start: start)
        }
    }

    /// `start`, with a line in a cloud helper's reply about the work it doesn't get.
    private func sayingWhatStays(_ ask: HelperStart, _ start: @escaping @MainActor (StartPermit, @escaping (ControlResponse) -> Void) -> Void)
        -> @MainActor (StartPermit, @escaping (ControlResponse) -> Void) -> Void {
        { permit, respond in
            guard permit.cloud else { return start(permit, respond) }
            let line = Task.detached { [folder = ask.folder, task = ask.task, isFromBox = ask.isFromBox] in
                let notes = [LocalState.reply(folder: folder, isFromBox: isFromBox), MacOnlyWork.note(folder: folder, task: task)].compactMap { $0 }
                return notes.isEmpty ? nil : notes.joined(separator: "\n")
            }
            start(permit) { response in
                Task { @MainActor in
                    var response = response
                    if response.ok, let line = await line.value { response.text = [response.text, line].compactMap { $0 }.joined(separator: "\n") }
                    respond(response)
                }
            }
        }
    }

    private func startInCloud(_ ask: HelperStart, _ cloud: CloudStart, reply: @escaping @MainActor (ControlResponse) -> Void,
                              start: @escaping @MainActor (StartPermit, @escaping (ControlResponse) -> Void) -> Void) {
        let book = SwarmBook.shared, me = ask.parent.id
        let respond: (ControlResponse) -> Void = { response in MainActor.assumeIsolated { reply(response) } }
        let go: @MainActor (UUID) -> Void = { [self] id in
            place(cloud, under: id, kind: ask.kind, for: "@\(ask.parent.label)", isFromBox: ask.isFromBox, call: ask.call, reply: reply) { start($0, respond) }
        }
        if let id = book.take(kind: ask.kind, for: me, project: cloud.project) { return go(id) }
        let earlier = book.swarm(for: me, project: cloud.project)
        // Only where nothing is billed: no message of theirs is a yes to a price they haven't seen.
        let asked = cloud.isMetered || cloud.refusal != nil ? nil : ask.parent.helpersUserAskedFor
        if isPhoneModeOn {
            if let asked {
                ask.parent.unaskedHelpersUsed = true
                book.open(me, project: cloud.project, terms: SwarmTerms(helpers: asked, boxes: 1, dollars: 0))
                if let id = book.take(kind: ask.kind, for: me, project: cloud.project) { return go(id) }
            }
            if earlier == nil, mayJoinUnasked(ask, cloud) { return start(StartPermit(cloud: true, mayStartBox: false), respond) }
            let why = cloud.isMetered ? "starting cloud helpers costs money (a box is \(cloud.price)), so the user has to say yes, and they are "
                : "the user has to say yes to cloud helpers, and they are "
            return reply(.failure(why + "away from the Mac. Do the task yourself" + (ask.isFromBox ? "" : ", or ask Naib to ask them")))
        }
        if ask.isFromBox, book.isRefused(cloud.project) {
            return reply(.failure("the user declined cloud helpers for this project a moment ago. Do the task yourself"))
        }
        if let refusal = cloud.refusal { return reply(.failure(refusal)) }
        let root = earlier?.root ?? me
        // One that names no count starts as many as the user asked for: more calls are on their way.
        let asksFor = ask.helpers == nil && ask.kinds == nil ? asked ?? ask.wanted : ask.wanted
        let wanted = ask.isFromBox ? min(asksFor, SwarmTerms.mostSuggestedByBox) : asksFor
        let kinds = ask.kinds ?? ask.kind.map { HelperKinds($0, wanted) }
        // More than the user's message covers is asked for as always.
        let goesAhead = asked.map { wanted <= $0 } ?? false
        let suggested = wanted
        let terms = SwarmTerms(helpers: suggested, boxes: ProjectBoxPlacing.boxes(for: suggested), dollars: min(SwarmTerms.usualDollars, cloud.left ?? 0), kinds: kinds)
        let facts = [kinds.map { "Helpers: \($0.words)." }, ask.groupLine].compactMap { $0 }
        let question = SwarmQuestion(root: root, title: "@\(ask.parent.label) wants to start helpers in the cloud",
                                     message: ((goesAhead ? [Self.startsByItself, ""] : []) + facts + [ask.place] + cloud.swarmNotes(earlier) + ["", ask.title + ":", ask.task]).joined(separator: "\n"),
                                     declined: "the user declined to start that maker", startsAfter: goesAhead ? Self.changeTime : nil)
        if goesAhead { ask.parent.unaskedHelpersUsed = true }
        askForSwarm(question, terms, cloud, count: 1, kind: ask.kind, call: ask.call) { [self] answer in
            switch answer {
            case .yes(let id): go(id)
            case .no(let refusal):
                if refusal.description == question.declined, ask.isFromBox { book.refuse(cloud.project) }
                reply(.failure(refusal.description))
            case .full(let waiting):
                var again = ask
                again.helpers = waiting
                // The next question names what is left over: this one.
                again.kinds = nil
                startInCloud(again, cloud, reply: reply, start: start)
            }
        }
    }

    /// Phone Mode has always let a local agent add one to a box that runs already, which costs
    /// nothing more, and so to a server the project is on. A cloud agent, or a project that isn't set to Cloud, needs a yes.
    private func mayJoinUnasked(_ ask: HelperStart, _ cloud: CloudStart) -> Bool {
        guard !ask.isFromBox, cloud.boxRuns, cloud.isSetting else { return false }
        return sessions.filter { CloudRegistry.project(of: $0.id) == cloud.project && !$0.isExitedProcess }.count < Self.unaskedOnBox
    }

    // MARK: - Naib

    /// Naib's start of `count` agents. With `helpers`, or once a yes was given, one yes covers the
    /// batch: at the Mac with the numbers the user sets, from the phone for exactly those named.
    func permitNaibHelpers(_ request: ControlRequest, in folder: String, whereTo: HelperPlace?, count: Int,
                           completion: @escaping @MainActor (Result<StartPermit, DelegationError>) -> Void) {
        if whereTo == .mac { return completion(.success(.local)) }
        CloudStart.look(folder, asked: whereTo == .cloud) { [self] cloud in
            guard let cloud else { return completion(.success(.local)) }
            guard let me = naib?.id else { return completion(.failure(DelegationError("Naib isn't running"))) }
            let book = SwarmBook.shared
            let go: @MainActor (UUID) -> Void = { [self] id in
                place(cloud, under: id, count: count, for: "Naib", call: request.call, reply: { completion(.failure(DelegationError($0.error ?? "no box"))) }) { completion(.success($0)) }
            }
            let earlier = book.swarm(for: me, project: cloud.project)
            // Naming more boxes than were allowed asks for a new yes: from the phone there is no other way to one.
            let wantsBoxes = earlier.map { min(request.boxes ?? 0, Self.boxPlacing.mostBoxes) > $0.terms.boxes } ?? false
            if !wantsBoxes, let id = book.take(count, for: me, project: cloud.project) { return go(id) }
            guard request.helpers != nil || earlier != nil || !cloud.isSetting else {
                return permitNaibStart(in: folder, userApproved: request.userApproved == true, call: request.call, completion: completion)
            }
            if let refusal = cloud.refusal { return completion(.failure(DelegationError(refusal))) }
            // Not cut to what today has left, which moves while the user answers.
            let terms = SwarmTerms(helpers: max(request.helpers ?? count, count), boxes: request.boxes ?? ProjectBoxPlacing.boxes(for: max(request.helpers ?? count, count)),
                                   dollars: request.dollars ?? SwarmTerms.usualDollars)
                .within(boxes: Self.boxPlacing.mostBoxes, dollars: cloud.dollarCap)
            if isPhoneModeOn {
                let ask = swarmAsk(terms, cloud, earlier, folder: folder)
                if let refusal = consentRefusal(ask, userApproved: request.userApproved == true) {
                    return completion(.failure(DelegationError("nothing was started: cloud helpers \(cloud.isMetered ? "cost money" : "need the user's yes"). " + refusal.description)))
                }
                // One yes, one batch.
                naibConsent.forget(prefix: ask.key)
                book.open(me, project: cloud.project, terms: terms)
                guard let id = book.take(count, for: me, project: cloud.project) else {
                    return completion(.failure(DelegationError("that yes covers \(terms.words), fewer than this call starts")))
                }
                return go(id)
            }
            askNaibsSwarm(terms, cloud, earlier, root: me, folder: folder, count: count, call: request.call) { answer in
                switch answer {
                case .success(let id): go(id)
                case .failure(let refusal): completion(.failure(refusal))
                }
            }
        }
    }

    private func askNaibsSwarm(_ terms: SwarmTerms, _ cloud: CloudStart, _ earlier: Swarm?, root: UUID, folder: String, count: Int, call: String?,
                               then: @escaping @MainActor (Result<UUID, DelegationError>) -> Void) {
        let question = SwarmQuestion(root: root, title: "Start Naib's helpers in the cloud?",
                                     message: (["Naib is starting makers in \(abbreviateHome(folder))."] + cloud.swarmNotes(earlier)).joined(separator: "\n"),
                                     declined: "the user didn't want cloud helpers started, so nothing was started")
        askForSwarm(question, terms, cloud, count: count, call: call) { [self] answer in
            switch answer {
            case .yes(let id): then(.success(id))
            case .no(let refusal): then(.failure(refusal))
            case .full(let waiting):
                // The user allowed fewer than one call starts: that is their answer, not a reason to ask again.
                guard waiting > 1 || count == 1 else {
                    return then(.failure(DelegationError("the user allowed fewer helpers than the \(count) this call starts. Start fewer")))
                }
                var more = terms
                more.helpers = max(waiting, count)
                askNaibsSwarm(more, cloud, SwarmBook.shared.swarm(for: root, project: cloud.project), root: root, folder: folder,
                              count: count, call: call, then: then)
            }
        }
    }

    private func swarmAsk(_ terms: SwarmTerms, _ cloud: CloudStart, _ earlier: Swarm?, folder: String) -> NaibAsk {
        let cents = Int((terms.dollars * 100).rounded())
        let sent = cloud.saysWhatIsSent ? " \(cloud.sent)" : ""
        let before = earlier.map { " You allowed \(cloud.words($0.terms)) before; this adds to it." } ?? ""
        guard cloud.isMetered else {
            return NaibAsk(key: "swarm|\(cloud.project)|\(terms.helpers)|", what: "\(terms.words) for \(abbreviateHome(folder))",
                           question: "Start \(terms.words) on your cloud server for \(abbreviateHome(folder))?\(before)\(sent)",
                           then: "start_agent again with helpers \(terms.helpers) and user_approved true")
        }
        return NaibAsk(key: "swarm|\(cloud.project)|\(terms.helpers)|\(terms.boxes)|\(cents)|", what: "\(terms.words) for \(abbreviateHome(folder))",
                       question: "Start \(terms.words) in the cloud for \(abbreviateHome(folder))? A box costs about \(cloud.price), and "
                           + "\(cloud.left.map(CloudSettings.dollars) ?? "an unknown amount") of today's \(CloudSettings.dollars(cloud.limit)) limit is left.\(before)\(sent)",
                       then: "start_agent again with helpers \(terms.helpers), boxes \(terms.boxes), dollars \(String(format: "%.2f", terms.dollars)) and user_approved true")
    }

    // MARK: - Both

    private struct SwarmQuestion {
        let root: UUID
        let title: String
        let message: String
        let declined: String
        var startsAfter: TimeInterval? = nil
    }

    private enum SwarmAnswer {
        case yes(UUID)
        case no(DelegationError)
        /// Others that waited for the same yes took all it allows; so many still want one.
        case full(Int)
    }

    /// Puts the question with its numbers up, or joins the one that is up. Every start waiting for
    /// it takes its place under the one yes.
    private func askForSwarm(_ question: SwarmQuestion, _ terms: SwarmTerms, _ cloud: CloudStart, count: Int, kind: SessionKind? = nil, call: String?,
                             then: @escaping @MainActor (SwarmAnswer) -> Void) {
        let key = "swarm|\(question.root)|\(cloud.project)"
        // One acted on is no longer on screen: whoever is left over asks anew.
        let open = agentTools.swarmOffers[key].flatMap { $0.isOpened ? nil : $0 }
        let offer = open ?? SwarmOffer(terms, mostBoxes: Self.boxPlacing.mostBoxes, mostDollars: cloud.dollarCap)
        offer.waiting += count
        agentTools.swarmOffers[key] = offer
        // Read by the window while it builds the question (MainWindowController).
        agentTools.swarmBeingAsked = offer
        let shown = offer.terms
        askUserForEach(question.title, question.message, key: key, call: call, declined: question.declined,
                       startsAfter: question.startsAfter, mayStart: { offer.terms == shown }) { [self] refusal in
            offer.waiting -= count
            if offer.waiting <= 0, agentTools.swarmOffers[key] === offer { agentTools.swarmOffers[key] = nil }
            if let refusal { return then(.no(refusal)) }
            let book = SwarmBook.shared
            if !offer.isOpened {
                offer.isOpened = true
                book.open(question.root, project: cloud.project, terms: offer.agreed)
            }
            guard let id = book.take(count, kind: kind, for: question.root, project: cloud.project) else { return then(.full(offer.waiting + count)) }
            then(.yes(id))
        }
        agentTools.swarmBeingAsked = nil
    }

    /// The box the helper goes to, just before it starts. When those the user allowed are full, they
    /// are asked for one more.
    private func place(_ cloud: CloudStart, under id: UUID, count: Int = 1, kind: SessionKind? = nil, for who: String, isFromBox: Bool = false, call: String?,
                       reply: @escaping @MainActor (ControlResponse) -> Void, then: @escaping @MainActor (StartPermit) -> Void) {
        let project = CloudProject(root: cloud.root, name: (cloud.root as NSString).lastPathComponent), book = SwarmBook.shared
        // The yes may have ended while a question was up: nothing starts under one that is over.
        guard let boxes = book.swarms.first(where: { $0.id == id && !$0.isClosed })?.terms.boxes else {
            return reply(.failure("the user's yes for these helpers is over. start_agent again asks them anew"))
        }
        // One call that starts several has one permit: each finds its box as it starts.
        guard count == 1 else { return then(StartPermit(cloud: true, mayStartBox: true, swarm: id, boxes: boxes)) }
        let refuse: @MainActor (String) -> Void = { why in
            book.giveBack(id, kind: kind)
            reply(.failure(why))
        }
        Task { @MainActor in
            switch await Self.boxPlacing.place(project, wanting: 1, atMost: boxes) {
            case .refused(let why): refuse(why)
            case .box(let slot): then(StartPermit(cloud: true, mayStartBox: true, swarm: id, box: slot.key))
            case .full(let count, let why):
                // There is only the one server, so no yes would add another.
                guard cloud.isMetered, !isPhoneModeOn, !(isFromBox && book.isRefused(cloud.project)) else { return refuse(why) }
                askForBox(cloud, beside: count, under: id, for: who, call: call) { [self] refusal in
                    if let refusal {
                        if refusal.description == Self.noOtherBox, isFromBox { book.refuse(cloud.project) }
                        return refuse(refusal.description)
                    }
                    book.allow(boxes: count + 1, id)
                    place(cloud, under: id, kind: kind, for: who, isFromBox: isFromBox, call: call, reply: reply, then: then)
                }
            }
        }
    }

    private static let noOtherBox = "the boxes the user allowed are full, and they didn't want another. Close a helper that is done, then start the next"

    /// Helpers waiting for the same box share one question.
    private func askForBox(_ cloud: CloudStart, beside count: Int, under id: UUID, for who: String, call: String?,
                           then: @escaping @MainActor (DelegationError?) -> Void) {
        let full = count == 1 ? "The box you allowed is full." : "The \(count) boxes you allowed are full."
        let left = cloud.left.map { "\(CloudSettings.dollars($0)) of today's \(CloudSettings.dollars(cloud.limit)) limit is left." }
            ?? "Sandtrout can't read what boxes have cost today, so no box can start until that is fixed."
        askUserForEach("Another cloud box for \(who)'s helpers?",
                       "\(full) Another costs about \(cloud.price). \(left) The helpers and dollars you allowed for this task stay as they are.",
                       key: "swarm-box|\(id)|\(count)", call: call, declined: Self.noOtherBox, then: then)
    }

    /// Ends the yeses whose task is over. Called with every process poll; without one it does nothing.
    func settleSwarms() {
        guard !SwarmBook.shared.swarms.isEmpty else { return }
        SwarmBook.shared.settle { id in
            guard let agent = sessions.first(where: { $0.id == id }) else { return mayComeBack(id) ? true : nil }
            switch agent.state {
            case .exited: return nil
            case .starting, .working, .needsInput: return true
            case .idle, .failed, .running:
                return agent.turnLog.running || !agent.turnLog.isQuiet || !agent.queue.isEmpty || !agent.runningSubagents.isEmpty
            }
        }
    }
}

extension CloudStart {
    /// The project isn't set to Cloud, so this may be the first the user hears of it, or it isn't on
    /// their server yet.
    var saysWhatIsSent: Bool { !isSetting || (!isMetered && !boxRuns) }

    /// Terms as the user is told them. A yes from when boxes were billed has dollars that no longer count.
    func words(_ terms: SwarmTerms) -> String { (isMetered ? terms : terms.within(boxes: 1, dollars: nil)).words }

    var sent: String {
        (isMetered ? "The box" : "The server") + " clones the project from GitHub, and gets the env files you agreed to for it"
            + (CloudSettings.sendsSetup ? " and your own maker setup (CLAUDE.md, skills)" : "")
            + ". Each maker there gets its account's sign-in, if you let \(isMetered ? "boxes" : "it") have that one"
            + (CloudSettings.sharesGitHub ? ", and your GitHub sign-in." : ".")
    }

    /// Whether there is a server to start agents on, asked without connecting to it. Tests answer for themselves.
    nonisolated(unsafe) static var hasKey: @Sendable () -> Bool = { DedicatedHost.configured() != nil }

    /// Why no helper can start in the cloud at all, before the user is asked anything.
    @MainActor
    var refusal: String? {
        let notSetUp = isSetUp ? nil : "cloud isn't set up on this Mac. The user can do that in Settings › Your server; until then use where mac"
        guard isMetered else { return notSetUp }
        guard let left else { return "Sandtrout can't read what boxes have cost today, so no box can start until that is fixed (trout doctor says more)" }
        guard left >= SwarmTerms.leastDollars else {
            return "today's limit for cloud boxes (\(CloudSettings.dollars(limit))) is used up. It starts again at midnight, and the user can raise it"
        }
        return notSetUp
    }

    /// For the question: the price, what the numbers mean, and what a yes adds to.
    func swarmNotes(_ earlier: Swarm?) -> [String] {
        var lines = [note]
        if saysWhatIsSent { lines.append(sent) }
        lines.append(isMetered ? "One yes covers this task, today, up to the numbers you set. Past them you are asked again, and once the dollars are spent "
            + "the project's box stops, whoever works on it. Its files are kept."
            : "One yes covers this task, today, up to the number of helpers you set. Past it you are asked again.")
        if let earlier { lines.append("You allowed \(words(earlier.terms)) before; this adds to it.") }
        return lines
    }
}
