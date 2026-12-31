import Combine
import XCTest
@testable import Sandtrout

final class AccountTests: XCTestCase {
    /// New Terminal asks on every keystroke; the files behind the answer are read when they change.
    @MainActor
    func testSignInsAreReadAgainOnlyWhenTheirFileChanges() async {
        let files = SignInFiles()
        let work = AgentAccount(id: "work", kind: .claude, name: "Work")
        files.set("one@example.com", at: Date(timeIntervalSince1970: 1))
        let signIns = SignInEmails(read: { _ in files.read() }, changedAt: { _ in files.changedAt })
        for _ in 0..<20 { XCTAssertEqual(signIns.email(of: work), "one@example.com") }
        await signIns.refresh()
        XCTAssertEqual(files.reads, 1)

        var redraws = 0
        let subscription = signIns.objectWillChange.sink { redraws += 1 }
        defer { subscription.cancel() }
        files.set("one@example.com", at: Date(timeIntervalSince1970: 2))
        await signIns.refresh()
        XCTAssertEqual(files.reads, 2)
        XCTAssertEqual(redraws, 0, "the file changed, who is signed in didn't")
        files.set(nil, at: Date(timeIntervalSince1970: 3))
        await signIns.refresh()
        XCTAssertNil(signIns.email(of: work))
        XCTAssertEqual(redraws, 1)
        XCTAssertEqual(files.reads, 3)
    }

    func testDefaultAccountNeverOverridesTheCLIRoot() {
        // Setting CLAUDE_CONFIG_DIR=~/.claude would create a second, separate Keychain sign-in.
        XCTAssertEqual(AgentAccount(id: "default", kind: .claude, name: "Default").environment, [:])
        XCTAssertEqual(AgentAccount(id: "default", kind: .codex, name: "Default").environment, [:])
    }

    func testExtraAccountsRunFromTheirOwnRoot() {
        let codex = AgentAccount(id: "work", kind: .codex, name: "Work")
        XCTAssertEqual(codex.environment["CODEX_HOME"], AccountStore.root.appendingPathComponent("codex/work").path)
        let claude = AgentAccount(id: "work", kind: .claude, name: "Work")
        XCTAssertEqual(claude.environment["CLAUDE_CONFIG_DIR"], AccountStore.root.appendingPathComponent("claude/work").path)
    }
}

/// Stands in for an account's sign-in file, read from any thread.
private final class SignInFiles: @unchecked Sendable {
    private let lock = NSLock()
    private var email: String?
    private var date: Date?
    private var count = 0
    var reads: Int { lock.withLock { count } }
    var changedAt: Date? { lock.withLock { date } }
    func set(_ email: String?, at date: Date) { lock.withLock { (self.email, self.date) = (email, date) } }
    func read() -> String? { lock.withLock { count += 1; return email } }
}
