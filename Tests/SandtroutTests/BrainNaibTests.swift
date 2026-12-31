import XCTest
@testable import Sandtrout

/// Naib on the server: its chat and plan as the service tells them, and what moves with it. All made up.
final class BrainNaibTests: XCTestCase {
    private func json(_ text: String) throws -> BrainJSON { try JSONDecoder().decode(BrainJSON.self, from: Data(text.utf8)) }

    private func agent(_ id: String, at: Int, _ state: String, organizer: Bool = true) -> String {
        #"{"id":"\#(id)","label":"naib","kind":"claude","state":"\#(state)","organizer":\#(organizer),"created_at":\#(at)}"#
    }

    private func message(_ id: String, to target: String, _ text: String, at: Int, from kind: String = "client", state: String = "read") -> String {
        #"{"id":"\#(id)","target":"\#(target)","target_label":"naib","sender":{"kind":"\#(kind)","label":"mac","id":"c"},"text":"\#(text)","state":"\#(state)","created_at":\#(at)}"#
    }

    private func state(agents: [String] = [], messages: [String] = [], replies: [String] = [], tasks: [String] = [], desk: String = "") throws -> BrainState {
        try XCTUnwrap(BrainState(snapshot: json(#"{"epoch":"e","seq":1,"agents":[\#(agents.joined(separator: ","))],"messages":[\#(messages.joined(separator: ","))],"replies":[\#(replies.joined(separator: ","))],"tasks":[\#(tasks.joined(separator: ","))],"desks":[\#(desk)]}"#)))
    }

    func testTheChatIsTheOwnersWordsAndNaibsRepliesInOrder() throws {
        let long = String(repeating: "word ", count: 300)
        let state = try state(
            agents: [agent("old", at: 1, "exited"), agent("new", at: 5, "idle"), agent("api", at: 2, "idle", organizer: false)],
            messages: [message("m1", to: "old", "first", at: 10), message("m2", to: "api", "not for Naib", at: 11), message("m3", to: "new", "@api finished", at: 12, from: "sandtrout"),
                       message("m4", to: "new", long, at: 30, state: "queued"), message("m5", to: "new", "gone", at: 31, state: "refused")],
            replies: [#"{"id":"r1","agent":"old","text":"One.\n\nTwo.","at":20}"#])
        XCTAssertEqual(state.naibChat.map(\.id), ["m1", "r1", "m4", "m5"], "an earlier conversation's lines stay in the chat")
        XCTAssertEqual(state.naibChat[1].text, "One.\n\nTwo.")
        XCTAssertFalse(state.naibChat[1].isOwners)
        XCTAssertEqual(state.naibChat[2].text, long.trimmingCharacters(in: .whitespaces), "whole, not its start")
        XCTAssertEqual(state.naibChat[2].step, .waiting)
        XCTAssertEqual(state.naibChat[3].step, .refused("the server refused it"))
    }

    func testTheOneThatRunsIsNaib() throws {
        XCTAssertEqual(try state(agents: [agent("runs", at: 1, "working"), agent("ended", at: 9, "exited")]).naib?.id, "runs")
        XCTAssertEqual(try state(agents: [agent("a", at: 1, "exited"), agent("b", at: 9, "exited")]).naib?.id, "b")
        XCTAssertNil(try state(agents: [agent("api", at: 1, "idle", organizer: false)]).naib)
    }

    func testThePlanFollowsTheEvents() throws {
        var state = try state(tasks: [#"{"id":"web","title":"Page","number":2,"status":"todo","deps":["api"],"owner_label":null}"#, #"{"id":"api","title":"Endpoint","number":1,"status":"running","deps":[],"owner_label":"bravo"}"#],
                              desk: #"{"id":"desk","goal":"open the shop"}"#)
        XCTAssertEqual(state.naibPlan.goal, "open the shop")
        XCTAssertEqual(state.naibPlan.tasks.map(\.id), ["api", "web"])
        XCTAssertEqual(state.naibPlan.tasks[0].owner, "bravo")
        XCTAssertEqual(state.naibPlan.ready, [])
        XCTAssertEqual(state.apply(BrainEvent(seq: 2, type: "task.changed", data: try json(#"{"id":"api","title":"Endpoint","number":1,"status":"done","deps":[]}"#))), .applied)
        XCTAssertEqual(state.naibPlan.ready.map(\.id), ["web"])
        _ = state.apply(BrainEvent(seq: 3, type: "task.changed", data: try json(#"{"id":"web","title":"Page","number":2,"status":"a later one","deps":[]}"#)))
        XCTAssertEqual(state.naibPlan.tasks[1].status, .blocked, "somebody has to look at it")
        _ = state.apply(BrainEvent(seq: 4, type: "task.removed", data: try json(#"{"id":"web"}"#)))
        XCTAssertEqual(state.naibPlan.tasks.map(\.id), ["api"])
        _ = state.apply(BrainEvent(seq: 5, type: "reply.changed", data: try json(#"{"id":"r","agent":"a","text":"Done.","at":7}"#)))
        XCTAssertEqual(state.naibChat.map(\.text), ["Done."])
    }

    func testNaibIsAskedForAsTheOrganizerWithoutAFolder() {
        var start = BrainStart(kind: "claude", label: "naib", cwd: "", task: "hello")
        start.isNaib = true
        XCTAssertEqual(start.fields["organizer"], .bool(true))
        XCTAssertNil(start.fields["cwd"])
        let command = BrainCommand(.importNaib(.object([:]), folders: ["/Users/made/up": "/srv/up"], isCheck: true))
        XCTAssertEqual(command.method, "organizer.import")
        XCTAssertEqual(command.params["maps"], .object(["/Users/made/up": .string("/srv/up")]))
        XCTAssertEqual(command.params["check"], .bool(true))
    }

    // MARK: - What moves

    private let day = Date(timeIntervalSince1970: 1_790_000_000)

    private func memory() -> NaibMemory {
        var memory = NaibMemory()
        memory.remember("pnpm test", section: .project, project: "/Users/made/up/shop", topic: "test", now: day)
        memory.remember("likes short answers", section: .preference, project: nil, topic: nil, now: day)
        memory.remember("token=abcdef123456", section: .lesson, project: nil, topic: nil, now: day)
        return memory
    }

    func testNothingThatLooksLikeAKeyIsPacked() throws {
        var plan = NaibPlan(goal: "open the shop", tasks: [PlanTask(id: "api", title: "Endpoint")])
        plan.tasks[0].brief = "use password: hunter22222"
        let notes = "# Threads\nask about the shop\n-----BEGIN MADE UP PRIVATE KEY-----\nbm90IGEga2V5\n-----END MADE UP PRIVATE KEY-----\napi_key = abcdef123456\nend"
        let (luggage, leftOut) = NaibLuggage.packed(memory: memory(), plan: plan, notes: notes)
        XCTAssertEqual(leftOut, 4)
        XCTAssertEqual(luggage.notes, "# Threads\nask about the shop\n\nend".replacingOccurrences(of: "\n\n", with: "\n"))
        XCTAssertEqual(luggage.memory.lessons, [])
        XCTAssertEqual(luggage.memory.preferences.count, 1)
        XCTAssertNil(luggage.plan.tasks[0].brief)
        let sent = String(decoding: try JSONEncoder().encode(XCTUnwrap(luggage.json)), as: UTF8.self)
        for secret in ["hunter22222", "abcdef123456", "bm90IGEga2V5"] { XCTAssertFalse(sent.contains(secret)) }
    }

    func testItComesBackWithThisMacsFolders() throws {
        let export = #"""
        {"format":"tako.organizer","version":1,"exported_at":"2026-12-30T10:00:00Z","notes":"new",
         "memory":{"projects":{"/srv/shop":[{"text":"make test","topic":"test","at":"2026-12-30T10:00:00Z"}],"/srv/other":[{"text":"rust","topic":"stack","at":"2026-12-30T10:00:00Z"}]},"preferences":[],"lessons":[]},
         "plan":{"goal":"g","tasks":[{"id":"web","title":"Page","deps":[],"status":"running","owner":"bravo","folder":"/srv/shop/web","ownerWorked":false,"announced":false}]}}
        """#
        let back = try XCTUnwrap(NaibLuggage(json(export))).unpacked(folders: ["/Users/made/up/shop": "/srv/shop"])
        XCTAssertEqual(back.plan.tasks[0].folder, "/Users/made/up/shop/web")
        var known = memory()
        known.take(back.memory)
        XCTAssertEqual(known.projects["/Users/made/up/shop"]?.map(\.text), ["make test"], "the newer test command replaces the old one")
        XCTAssertEqual(known.projects["/srv/other"]?.count, 1)
        XCTAssertEqual(known.preferences.count, 1)
        XCTAssertNil(NaibLuggage(try json(#"{"format":"something else","version":1}"#)))
    }

    func testAnOlderTestCommandDoesNotReplaceANewerOne() {
        var here = memory(), theirs = NaibMemory()
        theirs.remember("make test", section: .project, project: "/Users/made/up/shop", topic: "test", now: day.addingTimeInterval(-60))
        theirs.remember("likes tea", section: .preference, project: nil, topic: nil, now: day.addingTimeInterval(-60))
        here.take(theirs)
        XCTAssertEqual(here.projects["/Users/made/up/shop"]?.map(\.text), ["pnpm test"])
        XCTAssertEqual(here.preferences.map(\.text), ["likes short answers", "likes tea"])
    }

    func testARestedPlanCatchesUpWithTheOneOnTheServer() {
        func task(_ id: String, _ status: PlanTask.Status = .todo, deps: [String] = []) -> PlanTask {
            PlanTask(id: id, title: id, deps: deps, status: status)
        }
        var here = NaibPlan(goal: "g", tasks: [task("a", .done), task("b"), task("mine", deps: ["b"])])
        let there = NaibPlan(goal: "g", tasks: [task("a", .running), task("b", .done), task("removed"), task("new", deps: ["removed"])])
        here.catchUp(with: there, known: ["a", "b", "removed"])
        XCTAssertEqual(here.tasks.map(\.id), ["a", "b", "mine", "new"], "one that was taken out here stays out")
        XCTAssertEqual(here.tasks.map(\.status), [.done, .done, .todo, .todo])
        XCTAssertEqual(here.ready.map(\.id), ["mine", "new"])
    }

    func testCatchingUpKeepsWhatTheServerNeverGot() {
        var step = PlanTask(id: "a", title: "A"), running = PlanTask(id: "b", title: "B", owner: "mac-agent", status: .running)
        (step.folder, step.brief, running.ownerID) = ("/Users/made/up/shop", "the whole brief", UUID())
        var here = NaibPlan(tasks: [step, running])
        here.catchUp(with: NaibPlan(tasks: [PlanTask(id: "a", title: "Task a", owner: "api", status: .done), PlanTask(id: "b", title: "B", status: .blocked)]), known: ["a", "b"])
        XCTAssertEqual(here.tasks[0].status, .done)
        XCTAssertEqual([here.tasks[0].title, here.tasks[0].folder, here.tasks[0].brief], ["A", "/Users/made/up/shop", "the whole brief"])
        XCTAssertEqual(here.tasks[1], running, "its maker runs on this Mac")
        let back = NaibPlan(tasks: [PlanTask(id: "a", title: "A", status: .done), PlanTask(id: "new", title: "New")]).filled(from: NaibPlan(tasks: [step]))
        XCTAssertEqual(back.tasks.map(\.brief), ["the whole brief", nil])
        XCTAssertEqual(back.tasks[0].folder, "/Users/made/up/shop")
        XCTAssertEqual(back.tasks[0].status, .done)
        let another = NaibPlan(tasks: [PlanTask(id: "a", title: "Ask when to deploy")]).filled(from: NaibPlan(tasks: [step]))
        XCTAssertNil(another.tasks[0].folder, "a later plan used the id again")
        XCTAssertNil(another.tasks[0].brief)
    }

    /// The server's copies as its import and export make them: a Mac agent's task blocked, a long
    /// brief in a file there, a folder it doesn't have left out.
    func testAFailedMoveLeavesThePlanAsItWas() throws {
        var running = PlanTask(id: "api", title: "Endpoint", owner: "api-mac", status: .running), page = PlanTask(id: "page", title: "Page", deps: ["api"])
        (running.ownerID, running.folder, running.ownerWorked) = (UUID(), "/Users/made/up/shop", true)
        (page.folder, page.brief) = ("/Users/made/up/shop", String(repeating: "long ", count: 3_000))
        let before = NaibPlan(goal: "g", tasks: [running, page])
        let there = try XCTUnwrap(NaibLuggage(json(#"""
        {"format":"tako.organizer","version":1,"memory":{"projects":{},"preferences":[],"lessons":[]},"plan":{"goal":"g","tasks":[
         {"id":"api","title":"Endpoint","deps":[],"status":"blocked","owner":"api-mac","note":"it was running on the Mac when the plan was moved","ownerWorked":false,"announced":false},
         {"id":"page","title":"Page","deps":["api"],"status":"todo","brief":"Read /srv/sandtrout/briefs/page.md and do what it says.","ownerWorked":false,"announced":false}]}}
        """#))).plan
        var here = before
        here.catchUp(with: there, known: ["api", "page"])
        XCTAssertEqual(here, before)
        here.tasks[0].status = .done
        XCTAssertEqual(here.ready.map(\.id), ["page"], "what waits for it still starts")
        XCTAssertEqual(there.filled(from: before).tasks[1].brief, page.brief)
    }

    func testTheListForTheOwner() throws {
        let list = try XCTUnwrap(NaibMoveList(json(#"{"facts":3,"tasks":2,"has_notes":true,"notes":["left out: x"],"folders":[{"path":"/Users/made/up/shop","here":null,"guess":"/srv/shop","facts":2}],"checkouts":["/srv/shop"]}"#)))
        XCTAssertEqual(list.folders, [.init(path: "/Users/made/up/shop", here: nil, guess: "/srv/shop", facts: 2)])
        XCTAssertTrue(list.hasNotes)
        XCTAssertNil(NaibMoveList(try json(#"{"text":"something else"}"#)))
    }

    func testAnAgentsNameIsCompletedAfterAnAt() {
        let labels = ["api", "app", "web"]
        XCTAssertEqual(NaibMention.offers(for: "tell @ap", among: labels), ["api", "app"])
        XCTAssertEqual(NaibMention.offers(for: "tell @", among: labels), labels)
        XCTAssertEqual(NaibMention.offers(for: "tell @api ", among: labels), [])
        XCTAssertEqual(NaibMention.offers(for: "mail a@ap", among: labels), [])
        XCTAssertEqual(NaibMention.complete("tell @ap", with: "api"), "tell @api ")
    }
}
