import Foundation
import XCTest
@testable import Sandtrout

/// A made-up server with Naib on it, for pictures of its page: a chat, a group at work, and somebody
/// who needs the owner. The page reads it as it reads a real one.
@MainActor
final class NaibChatSample {
    /// Who needs the owner: an agent with a request, or Naib with a question of its own.
    enum Need { case request, question }

    let store = SessionStore(previewSessions: [])
    let service: BrainService
    private static let suite = "NaibChatSample"

    /// The caller sets `TerminalSessionFactory.surfaceOverride` first, so that no terminal opens.
    init(_ need: Need) async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: Self.suite))
        defaults.removePersistentDomain(forName: Self.suite)
        defaults.set(NaibPlace.server.rawValue, forKey: NaibPlace.key)
        service = BrainService(doors: BrainService.Doors(
            hostID: { "vm-1" },
            run: { _ in BoxCommandResult(exitCode: 0, stdout: "Token for mac. It is shown once:\ntest-window-token-0123456789\n", stderr: "", timedOut: false) },
            dial: { tell in NaibChatLine(need, tell) },
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) }), defaults: defaults)
        store.followBrain(service)
        service.startIfOn(notifier: AttentionNotifier())
        try await eventually("the service is there") { self.service.session.isLive }
        try await eventually("its makers have cards") { self.store.sessions.count >= 4 }
    }

    func end() {
        service.stop()
        UserDefaults(suiteName: Self.suite)?.removePersistentDomain(forName: Self.suite)
    }
}

@MainActor
private final class NaibChatLine: BrainConnection {
    private let need: NaibChatSample.Need
    private let tell: @MainActor (BrainLinkEvent) -> Void
    private let naib = "44444444-4444-4444-8444-444444444444", group = "33333333-3333-4333-8333-333333333333"
    private let bug = "11111111-1111-4111-8111-111111111111", tests = "22222222-2222-4222-8222-222222222222"
    private let review = "55555555-5555-4555-8555-555555555555"

    init(_ need: NaibChatSample.Need, _ tell: @escaping @MainActor (BrainLinkEvent) -> Void) { (self.need, self.tell) = (need, tell) }

    func close() {}

    func write(_ line: Data) {
        guard let asked = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let id = asked["id"] as? Int else { return }
        let result: String
        switch asked["method"] as? String {
        case "hello": result = #"{"protocol":1,"server_version":"0.1.0","capabilities":["agents","organizer"],"epoch":"e1","head":0}"#
        case "snapshot": result = snapshot
        case "subscribe": result = #"{"head":1}"#
        case "agent.question": result = #"{"question":\#(need == .question ? question : "null")}"#
        default: result = "{}"
        }
        let text = #"{"id":\#(id),"result":\#(result)}"#.replacingOccurrences(of: "\n", with: " ")
        // As over a real line: after whoever asked waits for it.
        Task { @MainActor in if let line = BrainLine(Data(text.utf8)) { tell(.lines([line])) } }
    }

    private var now: Int { Int(Date().timeIntervalSince1970) }

    private var question: String {
        #"{"id":"q1","text":"The old price comes from a cache. What should I do with it?","options":[{"key":1,"label":"Clear it on every price change","detail":"Always right, a little slower"},{"key":2,"label":"Keep it for one minute","detail":"Fast, and wrong for up to a minute"}]}"#
    }

    private func agent(_ id: String, _ label: String, _ kind: String, _ state: String, _ more: String) -> String {
        #"{"id":"\#(id)","label":"\#(label)","kind":"\#(kind)","cwd":"/home/u/work/atlas","project":"/home/u/work/atlas","tmux":"tako-\#(label)","state":"\#(state)","created_at":\#(now - 1_900),"depth":0,\#(more)}"#
    }

    private var snapshot: String {
        let mine = need == .question ? #""organizer":true,"reason":"What should I do with the cache?","reason_kind":"question""# : #""organizer":true"#
        let asks = need == .request
        let agents = [
            agent(naib, "naib", "claude", need == .question ? "needs_you" : "idle", mine),
            agent(bug, "price-bug", "claude", "working", #""activity":"Reading the cart""#),
            agent(tests, "price-tests", "codex", asks ? "needs_you" : "working", asks ? #""reason":"Bash: pnpm test --filter cart""# : #""activity":"Writing a test""#),
            agent(review, "price-review", "claude", "idle", #""last_reply":"The fix is right. I left one note.""#),
        ].joined(separator: ",")
        let request = #"{"id":"r1","kind":"permission","agent":"\#(tests)","agent_label":"price-tests","tool":"Bash","summary":"Bash: pnpm test --filter cart","detail":{"command":"pnpm test --filter cart"},"is_cut":false,"state":"pending","created_at":\#(now - 90)}"#
        func mineLine(_ number: Int, _ ago: Int, _ text: String) -> String {
            #"{"id":"m\#(number)","sender":{"kind":"client","label":"mac"},"target":"\#(naib)","target_label":"naib","text":"\#(text)","state":"read","created_at":\#(now - ago)}"#
        }
        func reply(_ number: Int, _ ago: Int, _ text: String) -> String { #"{"id":"s\#(number)","text":"\#(text)","at":\#(now - ago)}"# }
        let messages = [mineLine(1, 1_950, "Find out why the checkout shows an old price."), mineLine(2, 400, "Good. Make sure it can't come back.")].joined(separator: ",")
        let replies = [
            reply(1, 1_880, "Starting **checkout** with three makers: `price-bug` finds it, `price-tests` writes the test and `price-review` reads both."),
            reply(2, 520, "Found it. The cart keeps its own copy of the price:\\n\\n- the page is right\\n- the cart is up to an hour behind\\n\\n@price-bug is fixing it now."),
            reply(3, 380, "I asked @price-tests for a test that fails with the old price."),
        ].joined(separator: ",")
        return #"{"epoch":"e1","seq":1,"agents":[\#(agents)],"groups":[{"id":"\#(group)","name":"checkout","lead":"\#(bug)","members":["\#(bug)","\#(tests)","\#(review)"],"paused":false,"created_at":\#(now - 1_890)}],"messages":[\#(messages)],"replies":[\#(replies)],"approvals":[\#(asks ? request : "")]}"#
    }
}
