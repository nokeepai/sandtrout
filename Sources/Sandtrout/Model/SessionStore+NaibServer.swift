import Foundation

/// Where the move of Naib stands, for the page that shows it.
struct NaibMove: Equatable {
    enum Step: Equatable { case looking, moving, returning, restarting }

    /// What runs now. Only one at a time.
    var step: Step?
    var list: NaibMoveList?
    /// Folders the owner matched, by this Mac's path. Empty text: that one stays behind.
    var folders: [String: String] = [:]
    /// Lines that look like keys, which stay on this Mac.
    var secrets = 0
    var trouble: String?
    /// The switch in Settings was turned off: the chat asks before anything happens.
    var asksToReturn = false
}

/// Naib on the server: an agent of the service there, so it goes on while this Mac sleeps. It shows
/// as `naib` does here: no card, its terminal behind the round button, the chat in its own place.
/// There is one Naib. While its place isn't this Mac none starts here, also when the server can't
/// be reached; only the steps below change the place.
extension SessionStore {
    /// Read from the settings before the service is followed: the saved list is looked at first.
    var naibIsAway: Bool { (brain?.naibPlace ?? NaibPlace.saved()) != .mac }
    var naibPlanRests: Bool { brain?.naibPlanRests ?? BrainService.naibPlanRests() }

    // MARK: - Looking first

    /// Asks the service what it would take over. Changes nothing, here or there.
    func lookAtNaibMove() async {
        guard naibMove.step == nil, let brain else { return }
        (naibMove.step, naibMove.trouble) = (.looking, nil)
        defer { naibMove.step = nil }
        let packed = NaibLuggage.packed(memory: naibBrain.memory, plan: naibBrain.plan, notes: naibBrain.notes)
        naibMove.secrets = packed.leftOut
        guard let first = await checked(packed.luggage, brain) else { return }
        // A project of the same name is most likely the same one. The owner sees it, and can change it.
        let guesses = first.folders.filter { naibMove.folders[$0.path] == nil }.compactMap { folder in folder.guess.map { (folder.path, $0) } }
        guard !guesses.isEmpty else { return naibMove.list = first }
        guesses.forEach { naibMove.folders[$0.0] = $0.1 }
        naibMove.list = await checked(packed.luggage, brain)
    }

    func matchNaibFolder(_ path: String, with folder: String) async {
        guard naibMove.step == nil else { return }
        naibMove.folders[path] = folder
        await lookAtNaibMove()
    }

    private var matchedNaibFolders: [String: String] { naibMove.folders.filter { !$0.value.isEmpty } }

    private func checked(_ luggage: NaibLuggage, _ brain: BrainService) async -> NaibMoveList? {
        switch await takeOver(luggage, brain, isCheck: true) {
        case .success(let list): return list
        case .failure(let refusal):
            (naibMove.trouble, naibMove.list) = (refusal.why, nil)
            return nil
        }
    }

    private func takeOver(_ luggage: NaibLuggage, _ brain: BrainService, isCheck: Bool) async -> Result<NaibMoveList, BrainStartRefusal> {
        guard let data = luggage.json else { return .failure(.init("Naib's memory couldn't be read.")) }
        let answer = await brain.ask(.importNaib(data, folders: matchedNaibFolders, isCheck: isCheck))
        if case .gave(let json)? = answer, let list = NaibMoveList(json) { return .success(list) }
        return .failure(.init(Self.why(answer, brain)))
    }

    private static func why(_ answer: BrainSession.Answer?, _ brain: BrainService) -> String {
        switch answer {
        case nil: return BrainWords.unreachable(brain.status)
        case .refused(let why)?: return "Your server said no: " + BrainWords.clean(why)
        default: return "Your server gave no clear answer."
        }
    }

    // MARK: - To the server

    /// The one step the owner takes after reading the list. If the server says no to any part, Naib is
    /// back here with everything it had: nothing of this Mac's is given up before the server's Naib has
    /// started. If its answer never came, that one may run, so none starts here until it can be asked.
    func moveNaibToServer() async {
        guard naibMove.step == nil, !naibIsAway, let brain, naibMove.list != nil else { return }
        guard brain.session.state.naib?.isOpen != true else {
            return naibMove.trouble = "Naib already runs on your server."
        }
        guard !brain.owesNaibEnd else { return naibMove.trouble = "Naib's last stay on your server isn't settled yet. Try again in a moment." }
        (naibMove.step, naibMove.trouble) = (.moving, nil)
        defer { endNaibStep() }
        setPhoneMode(false)
        // `naib` means the server's as soon as the place changes.
        let mine = naib
        let wasRunning = mine.map { !$0.isExitedProcess } ?? false
        let watched = sessions.filter { naibWatches[$0.id] != nil || naibBrain.repeatWatches[$0.id] != nil }.map(\.label)
        brain.naibFolders = matchedNaibFolders
        brain.naibRanHere = wasRunning
        // First, so that none can start here from now on.
        brain.setNaibPlace(.moving)
        if let mine { close(mine) }
        let packed = NaibLuggage.packed(memory: naibBrain.memory, plan: naibBrain.plan, notes: naibBrain.notes).luggage
        guard let data = packed.json else { return stayHere("Naib's memory couldn't be read.", leftPlan: false, wasRunning) }
        let answer = await brain.ask(.importNaib(data, folders: matchedNaibFolders, isCheck: false))
        guard answer != .unknown else { return naibMove.trouble = Self.moveIsUnclear }
        guard case .gave(let json)? = answer, let taken = NaibMoveList(json) else { return stayHere(Self.why(answer, brain), leftPlan: false, wasRunning) }
        switch await startNaibOnServer(naibHandoff(taken, watched: watched)) {
        case .started?: finishNaibMove()
        case .unknown?: naibMove.trouble = Self.moveIsUnclear
        // A plan that was there before was never touched, and then none of ours was taken.
        case let refusal: stayHere(Self.why(refusal, brain), leftPlan: taken.tasks > 0, wasRunning)
        }
    }

    /// What the step left owed waited for its end.
    private func endNaibStep() {
        naibMove.step = nil
        settleNaibPlace()
    }

    static let moveIsUnclear = "Your server didn't say whether Naib arrived. Sandtrout finds out as soon as it can reach it. Until then none starts here, so that there are never two."

    /// The move failed for certain. `leftPlan`: the plan arrived there before it did.
    private func stayHere(_ why: String, leftPlan: Bool, _ wasRunning: Bool) {
        guard let brain else { return }
        if leftPlan {
            naibBrain.keepBeforeMove(NaibLuggage(memory: naibBrain.memory, plan: naibBrain.plan, notes: nil))
            (brain.owesNaibEnd, brain.naibPlanRests) = (true, true)
        }
        brain.setNaibPlace(.mac)
        naibMove.trouble = why + " Naib stays on this Mac."
        // An agent may have finished meanwhile, and what waits for it starts now.
        if !leftPlan { advancePlan() }
        if wasRunning { startNaib(task: "Moving you to the user's server didn't work, so you go on here. " + naibCarryOver()) }
    }

    /// Its server self runs. The plan here would move on by itself beside the one there, so it goes.
    private func finishNaibMove() {
        guard let brain else { return }
        naibBrain.keepBeforeMove(NaibLuggage(memory: naibBrain.memory, plan: naibBrain.plan, notes: nil))
        naibBrain.plan = NaibPlan()
        naibDigest = NaibDigest()
        naibWatches = [:]
        naibBrain.repeatWatches = [:]
        (brain.owesNaibEnd, brain.naibPlanRests) = (false, false)
        brain.setNaibPlace(.server)
        naibMove.list = nil
    }

    private func startNaibOnServer(_ handoff: String) async -> BrainSession.Answer? {
        guard let brain else { return nil }
        let kind = Self.naibKind
        var spec = LaunchSpec(label: NaibName.label, kind: kind, cwd: "")
        spec.options = AgentOptions(mode: .fullAccess, model: Self.naibModel(for: kind))
        var start = BrainStart(spec, cwd: "", task: sanitizeMessage(String(handoff.prefix(MessageLimit.characters))))
        start.isNaib = true
        return await brain.ask(.start(start))
    }

    private func naibHandoff(_ taken: NaibMoveList, watched: [String]) -> String {
        var text = "You are Naib, and you moved from the user's Mac to their server, where you go on while the Mac sleeps. "
            + "\(taken.facts) facts and \(taken.tasks) plan tasks came along" + (taken.hasNotes ? "; your notes are in notes.md in your folder." : ".")
        if !taken.remarks.isEmpty { text += " Not taken over as it was: " + Self.clip(taken.remarks.joined(separator: "; "), 2_000) + "." }
        if let said = naibBrain.userWords.said, SecretScan.reason(said) == nil {
            text += " The user last wrote: \"\(said)\"."
            if let answer = naibBrain.userWords.answer, SecretScan.reason(answer) == nil { text += " You answered: \"\(answer)\"." }
        }
        if !watched.isEmpty { text += " You were watching " + watched.map { "@" + $0 }.joined(separator: ", ") + ": watch those that run here again." }
        return text + " You no longer answer other makers' permission requests: only the user does. Call standup, plan show and recall, "
            + "then tell the user in two sentences that you are here and what comes next. Start nothing new for this message."
    }

    // MARK: - Back to this Mac

    /// `withoutServer`: it can't be reached, so Naib goes on here from before the move, and the one
    /// there is stopped as soon as the server is back. Until then the plan here starts nothing: the
    /// one there may still be at it.
    func bringNaibBack(withoutServer: Bool = false) async {
        guard naibMove.step == nil, naibIsAway, let brain else { return }
        (naibMove.step, naibMove.trouble) = (.returning, nil)
        defer { endNaibStep() }
        if withoutServer {
            // In the middle of a move the plan was never given up, and the kept one is from an earlier move.
            if brain.naibPlace == .moving {
                naibBrain.keepBeforeMove(NaibLuggage(memory: naibBrain.memory, plan: naibBrain.plan, notes: nil))
            } else if let before = naibBrain.beforeMove {
                naibBrain.plan = before.plan
            }
            (brain.owesNaibEnd, brain.naibPlanRests) = (true, true)
            return naibIsHere("You are back on the user's Mac, because their server can't be reached. Your plan is as it was before you moved there, "
                + "and nothing starts from it until Sandtrout has reached the server. ")
        }
        guard brain.naibPlace == .server else { return }
        let theirs = brain.session.state.naib
        if let trouble = await stopNaibOnServer() { return naibMove.trouble = trouble }
        // Its record stays there: the chat hangs on it, also after another move.
        guard let luggage = await exportFromServer() else {
            if let theirs { _ = await brain.ask(.resume(agent: theirs.id)) }
            return naibMove.trouble = "Your server didn't give back what Naib knows, so it stays there."
        }
        let back = luggage.unpacked(folders: brain.naibFolders)
        unpack(back)
        naibBrain.keepBeforeMove(NaibLuggage(memory: back.memory, plan: back.plan, notes: nil))
        // Its copy there would brief agents beside the one here. Owed first: Sandtrout may quit any time.
        (brain.owesNaibEnd, brain.naibPlanRests) = (true, true)
        if await brain.ask(.clearPlan).isTaken { (brain.owesNaibEnd, brain.naibPlanRests) = (false, false) }
        naibIsHere("You are back on the user's Mac, with your memory, plan and notes from the server. ")
    }

    private func naibIsHere(_ words: String) {
        brain?.setNaibPlace(.mac)
        startNaib(task: words + "Call standup, plan show and recall. Watch the makers you still wait for again.")
    }

    private func unpack(_ luggage: NaibLuggage) {
        naibBrain.memory.take(luggage.memory)
        naibBrain.plan = withOwners(luggage.plan.filled(from: naibBrain.beforeMove?.plan))
        if let notes = luggage.notes { naibBrain.replaceNotes(notes) }
    }

    private func withOwners(_ plan: NaibPlan) -> NaibPlan {
        var plan = plan
        for index in plan.tasks.indices {
            // Its owner's next finish is about the task only when it is at work already.
            let owner = plan.tasks[index].owner.flatMap(find)
            plan.tasks[index].ownerID = owner?.id
            plan.tasks[index].ownerWorked = owner?.state == .working
        }
        return plan
    }

    private func exportFromServer() async -> NaibLuggage? {
        guard case .gave(let json)? = await brain?.ask(.exportNaib) else { return nil }
        return NaibLuggage(json)
    }

    /// Nil once none runs there.
    private func stopNaibOnServer() async -> String? {
        guard let brain else { return "There is no server." }
        guard brain.session.isLive else { return BrainWords.unreachable(brain.status) }
        // Also one that ended: the service starts it again by itself when its terminal was lost.
        guard let theirs = brain.session.state.naib else { return nil }
        let answer = await brain.ask(.stop(agent: theirs.id))
        guard answer == .done else { return Self.why(answer, brain) }
        for _ in 0..<120 {
            if brain.session.state.agents[theirs.id]?.isOpen != true { return nil }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return "Naib on your server didn't stop. Try again."
    }

    // MARK: - While it is there

    /// The plan Naib works on now, wherever it is.
    var naibPlanNow: NaibPlan { naibIsAway ? brain?.session.state.naibPlan ?? NaibPlan() : naibBrain.plan }

    /// The owner's words from the chat, into the turn it is in, as typed in its terminal. Nil once
    /// the service has them; from then on it brings them, also while this Mac sleeps.
    func writeToNaib(_ text: String) async -> String? {
        guard let brain, let theirs = brain.session.state.naib, theirs.isOpen else { return "Naib isn't running on your server." }
        if let refusal = MessageLimit.refusal(text) { return refusal }
        switch await brain.ask(.messageAgent(theirs.id, text: text, now: true, writer: nil)) {
        case .sent?, .done?: return nil
        case .unknown?: return "Your server gave no clear answer, so the message may have arrived. Look in Naib's terminal before you send it again."
        case let answer: return Self.why(answer, brain)
        }
    }

    /// Opened from its button: one that ended goes on, and one that is gone starts anew. It runs or
    /// starts there, never here.
    func startNaibThere() {
        guard let brain, brain.naibPlace == .server, naibMove.step == nil, brain.session.isLive else { return }
        if let theirs = brain.session.state.naib {
            if !theirs.isOpen { askBrain(.resume(agent: theirs.id), "Naib wasn't started.") }
            return
        }
        Task { naibMove.trouble = await startedAnew("Your last conversation is gone. " + Self.freshStart) }
    }

    /// Nil once it runs there.
    private func startedAnew(_ handoff: String) async -> String? {
        let answer = await startNaibOnServer(handoff)
        if case .started? = answer { return nil }
        return brain.map { Self.why(answer, $0) }
    }

    private static let freshStart = "You are Naib, on the user's server. Call standup, plan show and recall, and read notes.md in your folder to pick up."

    /// Another CLI or model: the one there ends, and a new one starts where it was.
    func startNaibAnewThere() async {
        guard naibMove.step == nil, let brain, brain.naibPlace == .server else { return }
        (naibMove.step, naibMove.trouble) = (.restarting, nil)
        defer { naibMove.step = nil }
        let old = brain.session.state.naib
        if let trouble = await stopNaibOnServer() { return naibMove.trouble = trouble }
        if let trouble = await startedAnew(Self.freshStart) {
            if let old { _ = await brain.ask(.resume(agent: old.id)) }
            naibMove.trouble = trouble
        }
    }

    /// After every change: a move without a clear end is settled, and what is owed there is done.
    func settleNaibPlace() {
        guard let brain, brain.session.isLive, naibMove.step == nil else { return }
        if brain.naibPlace == .moving { settleNaibMove(brain) }
        // Changing the place comes back here at once, so what is owed may be on its way already.
        guard naibMove.step == nil, brain.naibPlace == .mac, brain.owesNaibEnd else { return }
        naibMove.step = .returning
        Task {
            defer { naibMove.step = nil }
            await endNaibThere(brain)
        }
    }

    private func settleNaibMove(_ brain: BrainService) {
        let theirs = brain.session.state.naib
        if theirs?.isOpen == true {
            naibMove.trouble = nil
            return finishNaibMove()
        }
        // One that ended at once may be started again by the service. Its plan may have arrived too.
        let arrived = Set(brain.session.state.tasks.keys)
        let isOurs = !arrived.isEmpty && arrived == Set(naibBrain.plan.tasks.map(\.id))
        if isOurs {
            naibBrain.keepBeforeMove(NaibLuggage(memory: naibBrain.memory, plan: naibBrain.plan, notes: nil))
            (brain.owesNaibEnd, brain.naibPlanRests) = (true, true)
        } else if let theirs {
            askBrain(.stop(agent: theirs.id), "Naib on your server wasn't stopped.")
        }
        brain.setNaibPlace(.mac)
        naibMove.trouble = "The move to your server was cut off, so Naib stayed on this Mac."
        if !isOurs { advancePlan() }
        if brain.naibRanHere { startNaib(task: "Moving you to the user's server was cut off, so you go on here. " + naibCarryOver()) }
    }

    /// Naib goes on here, so the one there ends, and its plan. What became of the plan meanwhile comes along.
    private func endNaibThere(_ brain: BrainService) async {
        let wasRunning = brain.session.state.naib?.isOpen == true
        guard await stopNaibOnServer() == nil, let luggage = await exportFromServer() else { return }
        let back = luggage.unpacked(folders: brain.naibFolders)
        naibBrain.memory.take(back.memory)
        if !back.plan.tasks.isEmpty { naibBrain.keepLeftBehind(back) }
        if brain.naibPlanRests {
            var plan = naibBrain.plan
            plan.catchUp(with: withOwners(back.plan), known: Set(naibBrain.beforeMove?.plan.tasks.map(\.id) ?? []))
            naibBrain.plan = plan
        }
        guard await brain.ask(.clearPlan).isTaken else { return }
        (brain.owesNaibEnd, brain.naibPlanRests) = (false, false)
        let started = advancePlan()
        if naib != nil, !back.plan.tasks.isEmpty {
            addToNaibDigest(NaibEvent(label: "plan", kind: .plan((["the user's server was reached, and your plan has what was done there"] + started).joined(separator: "; "))))
        }
        guard wasRunning else { return }
        report(UserFacingError(headline: "Naib on your server was stopped.",
                               detail: "What it had learned came along, and what it had done of the plan. Its last plan is also kept in organizer-from-server.json, in Sandtrout's folder in Application Support."))
    }

    /// One that runs there though this Mac never moved it: from another Mac, or before Sandtrout was set
    /// up again. The owner decides; the one here ends.
    func useNaibOnServer() {
        guard naibMove.step == nil, !naibIsAway, let brain, brain.session.state.naib?.isOpen == true else { return }
        setPhoneMode(false)
        if let naib { close(naib) }
        finishNaibMove()
    }
}

private extension BrainSession.Answer? {
    /// The service did it, as far as it said.
    var isTaken: Bool {
        switch self {
        case .gave?, .done?: return true
        default: return false
        }
    }
}
