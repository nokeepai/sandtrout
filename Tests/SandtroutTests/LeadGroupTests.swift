import XCTest
@testable import Sandtrout

/// Groups an agent leads: whose they are, who is in them, and what they never let an agent do.
@MainActor
final class LeadGroupTests: XCTestCase {
    private func agent(_ label: String, helperOf lead: TerminalSession? = nil, in group: UUID? = nil) -> TerminalSession {
        var spec = LaunchSpec(label: label, kind: .claude, cwd: "/tmp")
        if let lead {
            spec.delegatedBy = Delegator(session: lead.id, label: lead.label, depth: 1)
            spec.show = .subagent
            spec.group = group
        }
        let session = TerminalSession(spec: spec, resume: false)
        session.apply(.processStarted, source: "test", force: .idle)
        return session
    }

    private func store(_ sessions: [TerminalSession]) -> SessionStore {
        let store = SessionStore(previewSessions: sessions, previewLayout: .grid)
        sessions.forEach { $0.store = store }
        return store
    }

    func testAnAgentLeadsOneGroupOfItsOwn() throws {
        let lead = agent("lead"), other = agent("other"), store = store([lead, other])
        let made = try XCTUnwrap(store.groupLed(by: lead, named: "Search"))
        XCTAssertEqual(made.lead, lead.id)
        XCTAssertEqual(store.groupLed(by: lead, named: "#search")?.id, made.id, "the same name means the same ring")
        XCTAssertEqual(store.groups.count, 1)
        XCTAssertTrue(store.leadRefusal("second", for: lead)?.contains("lead #search already") == true)
        XCTAssertTrue(store.leadRefusal("search", for: other)?.contains("can't use #search") == true)
        XCTAssertNil(store.leadRefusal("fresh", for: other))
        XCTAssertNotNil(store.leadRefusal(" # ", for: other))
    }

    func testAnAgentTheOwnerGroupedStartsNoOtherGroup() throws {
        let one = agent("one"), two = agent("two"), store = store([one, two])
        let owners = try XCTUnwrap(store.createGroup("Owners", of: [one, two]))
        XCTAssertNil(owners.lead)
        XCTAssertNotNil(store.leadRefusal("owners", for: one), "nor does it take over that one")
        XCTAssertNil(store.groupLed(by: one, named: "mine"))
        XCTAssertEqual(store.groups.count, 1)
    }

    func testHelpersCountInTheGroupWithoutATileOfTheirOwn() throws {
        let lead = agent("lead"), setup = store([lead])
        let group = try XCTUnwrap(setup.groupLed(by: lead, named: "search"))
        let helper = agent("helper", helperOf: lead, in: group.id), stranger = agent("stranger", helperOf: lead)
        let store = store([lead, helper, stranger])
        store.groups = setup.groups
        XCTAssertEqual(store.everyone(in: group).map(\.label), ["lead", "helper"])
        XCTAssertEqual(store.members(of: group).map(\.label), ["lead"])
        XCTAssertEqual(store.group(of: helper)?.id, group.id)
        helper.apply(.userSubmitted, source: "test", force: .working)
        XCTAssertEqual(store.phase(of: group), .working(1))
        XCTAssertNil(store.leadRefusal("search", for: helper), "its helpers join the same ring")
        XCTAssertNotNil(store.leadRefusal("other", for: helper))
    }

    /// A lead, its ring "search" and helpers in it, as they start: nested.
    private func ring(_ labels: [String]) throws -> (SessionStore, UUID, [TerminalSession]) {
        let lead = agent("lead"), setup = store([lead])
        let group = try XCTUnwrap(setup.groupLed(by: lead, named: "search"))
        let helpers = labels.map { agent($0, helperOf: lead, in: group.id) }, store = store([lead] + helpers + [agent("other")])
        store.groups = setup.groups
        return (store, group.id, helpers)
    }

    func testOpeningTheRingGivesEveryHelperATileAndChangesNothingElse() throws {
        let (store, id, helpers) = try ring(["one", "two"])
        var group: SessionGroup { store.groups[0] }
        store.open(group)
        XCTAssertEqual(store.visibleIDs.count, 3)
        XCTAssertEqual(store.members(of: group).map(\.label), ["lead", "one", "two"])
        XCTAssertEqual(store.everyone(in: group).count, 3, "nobody counts twice")
        XCTAssertTrue(SidebarHelpers(store: store, actions: SessionActions(newSession: {}, rename: { _ in }, releaseLabel: { _ in }, restart: { _ in }, close: { _ in }, review: { _ in })).children.isEmpty)
        XCTAssertTrue(helpers.allSatisfy { $0.spec.isUnderLead && $0.spec.delegatedBy != nil }, "still the lead's, for its result, its sleep and to close")
        XCTAssertNil(store.leadRefusal("search", for: helpers[0]), "its helpers still join the same ring")
        XCTAssertEqual(store.groupOfHelpers(startedBy: helpers[0])?.id, id)
        store.confirmHandler = { _, _, _ in }
        store.applyStatusLine(session: helpers[0], json: ["cost": ["total_cost_usd": 21.0]])
        XCTAssertEqual(store.groups.first?.isPaused, true, "the limit holds with tiles too")
        store.removeFromGroup(helpers[0])
        XCTAssertEqual(store.groups.first?.closedDollars, 21, "taking it out gives nothing back")
        XCTAssertEqual(store.spend(of: group).dollars, 21, "and it isn't counted twice")
    }

    func testHelpersWithATileInTheRingAreStillReachedWhenTheirLeadIsGone() throws {
        let (store, _, helpers) = try ring(["one", "two"])
        let lead = try XCTUnwrap(store.find("lead"))
        store.open(store.groups[0])
        XCTAssertEqual(store.helpersLeft(by: lead.id).map(\.label), ["one", "two"])
        helpers[0].apply(.userSubmitted, source: "test", force: .starting)
        store.stopHelpers(of: lead.id)
        XCTAssertTrue(helpers[0].stopWhenUp)
        store.openTerminal(helpers[1])
        store.presentHelper(helpers[1], as: .subagent)
        store.openTerminal(helpers[1])
        XCTAssertEqual(store.helpersLeft(by: lead.id).map(\.label), ["one"], "one the owner took over is theirs")
    }

    func testShowingTheRingBesideAnotherGivesTilesTooAndAHandMadeChoiceStays() throws {
        let (store, id, helpers) = try ring(["one", "two"])
        store.openTerminal(helpers[0])
        XCTAssertEqual(store.openGroupID, id, "it stays in its ring")
        store.presentHelper(helpers[0], as: .subagent)
        XCTAssertEqual(helpers[0].spec.group, id)
        store.choose(try XCTUnwrap(store.find("other")))
        store.toggleBeside(id)
        XCTAssertEqual(store.visibleIDs.count, 3, "other, the lead and two")
        XCTAssertTrue(helpers[0].spec.isSubagent)
        XCTAssertFalse(helpers[1].spec.isSubagent)
        XCTAssertEqual(store.everyone(in: store.groups[0]).map(\.label), ["lead", "two", "one"])
        let saved = try JSONDecoder().decode(LaunchSpec.self, from: JSONEncoder().encode(helpers[0].spec))
        XCTAssertEqual(saved.shownBy, .owner, "also after a restart of Sandtrout")
    }

    /// It used to end in the log as "target gone", and nobody heard it.
    func testAResultWhoseLeadStoppedReachesNaib() throws {
        var spec = LaunchSpec(label: "naib", kind: .claude, cwd: "/tmp")
        spec.naib = true
        let naib = TerminalSession(spec: spec, resume: false), lead = agent("lead"), helper = agent("helper", helperOf: lead)
        let store = store([naib, lead, helper])
        helper.apply(.userSubmitted, source: "test", force: .working)
        store.leadStopped(lead)
        XCTAssertEqual(store.helpersHeirs[lead.id], .user, "they finish, and the owner hears it")
        store.handHelpersToNaib(of: lead.id)
        lead.apply(.childExited(0), source: "test")
        let result = TurnResult(number: 1, status: .failed, reason: "rate limited", reply: nil, messages: [], endedAt: Date())
        store.reportDelegated(helper, result, facts: WorkFacts())
        XCTAssertTrue(store.naibDigest.events.contains { $0.line.contains("@helper") && $0.line.contains("rate limited") }, "with its error text")
    }

    func testALeadWithNothingRunningLeavesNoQuestion() {
        let lead = agent("lead"), helper = agent("helper", helperOf: lead), store = store([lead, helper])
        store.leadStopped(lead)
        XCTAssertNil(store.helpersHeirs[lead.id])
    }

    func testAGroupPausesAtItsLimitAndGoesOnWhenTheOwnerSaysSo() throws {
        let lead = agent("lead"), setup = store([lead])
        let group = try XCTUnwrap(setup.groupLed(by: lead, named: "search"))
        let claude = agent("claude", helperOf: lead, in: group.id), codex = agent("codex", helperOf: lead, in: group.id)
        let store = store([lead, claude, codex])
        store.groups = setup.groups
        codex.turnLog.began()
        var questions: [String] = [], answer: ((Bool) -> Void)?
        store.confirmHandler = { _, message, done in questions.append(message); answer = done }
        store.applyStatusLine(session: claude, json: ["cost": ["total_cost_usd": 19.5]])
        XCTAssertTrue(questions.isEmpty)
        XCTAssertEqual(store.spend(of: group), GroupSpend(dollars: 19.5, unknown: 1), "Codex gives no price, and none is made up")
        store.applyStatusLine(session: claude, json: ["cost": ["total_cost_usd": 20.25]])
        store.applyStatusLine(session: claude, json: ["cost": ["total_cost_usd": 20.5]])
        XCTAssertEqual(questions.count, 1, "asked once")
        XCTAssertTrue(questions[0].contains("1 helper with unknown cost"), questions[0])
        XCTAssertTrue(store.leadRefusal("search", for: lead)?.contains("paused") == true, "no other helper starts")
        answer?(true)
        XCTAssertNil(store.leadRefusal("search", for: lead))
        XCTAssertEqual(store.groups.first.map(store.limit), 40)
        store.keepSpend(of: claude)
        XCTAssertEqual(store.groups.first?.closedDollars, 20.5, "closing a helper gives nothing back")
    }

    func testAPauseHoldsWhoeverStartsWorkingAndRemembersWhomItCutOff() throws {
        let lead = agent("lead"), setup = store([lead])
        let group = try XCTUnwrap(setup.groupLed(by: lead, named: "search"))
        let busy = agent("busy", helperOf: lead, in: group.id), waiting = agent("waiting", helperOf: lead, in: group.id)
        let store = store([lead, busy, waiting])
        store.groups = setup.groups
        store.groups[0].isPaused = true
        store.groups[0].stopped = [busy.id]
        let saved = try JSONDecoder().decode([SessionGroup].self, from: JSONEncoder().encode(store.groups))
        XCTAssertEqual(saved[0].stopped, [busy.id], "also after a restart of Sandtrout")
        XCTAssertNotNil(store.leadRefusal("search", for: waiting), "a member starts none either")
        store.goOn(group.id, upTo: 40)
        XCTAssertNil(store.groups[0].isPaused)
        XCTAssertNil(store.groups[0].stopped)
    }

    /// Leaving the group out used to start helpers past its limit.
    func testALeadsGroupOutlivesItWhileItsHelpersWork() throws {
        let lead = agent("lead"), setup = store([lead])
        let group = try XCTUnwrap(setup.groupLed(by: lead, named: "search"))
        let helper = agent("helper", helperOf: lead, in: group.id), store = store([lead, helper])
        store.groups = setup.groups
        store.removeFromGroup(lead)
        XCTAssertEqual(store.groups.map(\.id), [group.id], "its limit and pause are kept there")
        helper.spec.group = nil
        store.groupsChanged()
        XCTAssertTrue(store.groups.isEmpty)
    }

    func testAHelperOnASilentServerCountsAsUnheard() {
        let lead = agent("lead"), helper = agent("helper", helperOf: lead), store = store([lead, helper])
        helper.apply(.userSubmitted, source: "test", force: .working)
        func unheard() -> Bool { SidebarHelpers(store: store, actions: SessionActions(newSession: {}, rename: { _ in }, releaseLabel: { _ in }, restart: { _ in }, close: { _ in }, review: { _ in })).isUnheard(under: lead.id) }
        XCTAssertFalse(unheard())
        helper.silence = Silence(lastHeard: nil, reason: "no link")
        XCTAssertTrue(unheard(), "no spinner for it")
    }

    func testAnAgentTheOwnerAddedToALeadsGroupStillStartsHelpers() throws {
        let lead = agent("lead"), guest = agent("guest"), store = store([lead, guest])
        let group = try XCTUnwrap(store.groupLed(by: lead, named: "search"))
        store.add(guest, to: group.id)
        XCTAssertEqual(store.group(of: guest)?.id, group.id)
        XCTAssertNil(store.groupOfHelpers(startedBy: guest))
        XCTAssertEqual(store.groupOfHelpers(startedBy: lead)?.id, group.id)
    }

    func testStopAllAlsoReachesAHelperThatIsStillStarting() {
        let lead = agent("lead"), helper = agent("helper", helperOf: lead), store = store([lead, helper])
        helper.apply(.processStarted, source: "test", force: .starting)
        store.stopHelpers(of: lead.id)
        XCTAssertTrue(helper.stopWhenUp)
    }

    /// It was dropped with the lead's queue.
    func testAResultStillQueuedAtAStoppedLeadIsHandedOver() throws {
        let naib = TerminalSession(spec: { var spec = LaunchSpec(label: "naib", kind: .claude, cwd: "/tmp"); spec.naib = true; return spec }(), resume: false)
        let lead = agent("lead"), helper = agent("helper", helperOf: lead), store = store([naib, lead, helper])
        store.helpersHeirs[lead.id] = .naib
        let message = AgentMessage(text: "the answer is 42", from: MessageSender(helper))
        helper.spec.delegatedBy?.resultID = message.id
        store.resultMoved(message, .targetGone("@lead exited"))
        XCTAssertTrue(store.naibDigest.events.contains { $0.line.contains("the answer is 42") })
        XCTAssertEqual(helper.spec.delegatedBy?.reported, true)
    }

    /// A brief names no sender, so it looked like the owner's own words.
    func testATaskFromAnotherAgentIsNoOrderForHelpers() {
        let agent = agent("worker"), task = "Port the parser. Use 5 helpers."
        agent.spec.memory = SessionMemory()
        agent.spec.memory?.task = task
        XCTAssertTrue(agent.isGivenTask(task, takesTask: true))
        XCTAssertTrue(agent.isGivenTask(task + "\n\n(Team board: none)", takesTask: false))
        XCTAssertFalse(agent.isGivenTask("use 2 helpers", takesTask: false))
        agent.userPrompt = task
        agent.promptIsGiven = true
        XCTAssertNil(agent.helpersUserAskedFor)
        agent.promptIsGiven = false
        XCTAssertEqual(agent.helpersUserAskedFor, 5)
        agent.startedByUser(with: task)
        XCTAssertFalse(agent.isGivenTask(task, takesTask: true))
    }

    func testAPausedLeadStartsNoHelperWithoutNamingTheGroup() async throws {
        let lead = agent("lead"), store = store([lead])
        _ = try XCTUnwrap(store.groupLed(by: lead, named: "search"))
        store.groups[0].isPaused = true
        store.confirmHandler = { _, _, _ in XCTFail("nobody is asked") }
        var request = ControlRequest(cmd: .new)
        (request.kind, request.text) = ("claude", "look at the tests")
        let response: ControlResponse = await withCheckedContinuation { done in
            ControlHandler(store: store, caller: .session(lead.id.uuidString)).handle(request) { done.resume(returning: $0) }
        }
        XCTAssertTrue(response.error?.contains("paused") == true, response.error ?? "it started")
    }

    func testALeadHearsOnceThatItsHelperWaitsForTheUser() {
        let lead = agent("lead"), helper = agent("helper", helperOf: lead, in: UUID())
        let store = store([lead, helper])
        lead.apply(.processStarted, source: "test", force: .working)
        helper.apply(.processStarted, source: "test", force: .needsInput("Allow npm publish?"))
        store.tellLeadOfWait(helper)
        store.tellLeadOfWait(helper)
        XCTAssertEqual(lead.queue.filter { $0.text.contains("@helper can't go on") && $0.text.contains("Allow npm publish?") }.count, 1)
        helper.apply(.processStarted, source: "test", force: .working)
        XCTAssertFalse(helper.delegatedReport.saidWaiting, "the next wait is told again")
    }

    func testTheHelpersGroupSurvivesARestart() throws {
        var spec = LaunchSpec(label: "helper", kind: .codex, cwd: "/tmp")
        spec.group = UUID()
        XCTAssertEqual(try JSONDecoder().decode(LaunchSpec.self, from: JSONEncoder().encode(spec)).group, spec.group)
        let old = #"{"id":"00000000-0000-0000-0000-000000000009","name":"Old","members":[],"messages":[]}"#
        XCTAssertNil(try JSONDecoder().decode(SessionGroup.self, from: Data(old.utf8)).lead, "rings saved by the last version still load")
    }
}
