import CryptoKit
import XCTest
@testable import Sandtrout

/// What a page is, and what it may ask for.
@MainActor
final class AgentPageTests: XCTestCase {
    private let id = "0123456789ab"

    private func page(_ fields: [String: BrainJSON] = [:]) throws -> AgentPage {
        let base: [String: BrainJSON] = ["id": .string(id), "title": .string("Shop"), "maker_label": .string("api"), "project": .string("/work/shop"),
                                         "version": .int(1), "data": .array([.string("orders")]), "pinned": .bool(true), "made_at": .int(5), "updated_at": .int(9)]
        return try XCTUnwrap(AgentPage(.object(base.merging(fields) { _, new in new })))
    }

    private func answer(_ html: String, version: Int = 1) -> BrainJSON { .object(["html": .string(html), "version": .int(version)]) }

    func testARecordWhoseIdCouldBeAnotherAddressIsRefused() {
        for bad in ["", "a/b", "a.b", "a@b", "A", "a:1", "a\n", String(repeating: "a", count: 41)] {
            XCTAssertNil(AgentPage(.object(["id": .string(bad), "version": .int(1)])), bad)
        }
        XCTAssertNil(AgentPage(.object(["id": .string(id), "version": .int(0)])))
    }

    func testTheStateKeepsThemPinnedOnesFirst() throws {
        func record(_ id: String, _ title: String, pinned: Bool) -> BrainJSON {
            .object(["id": .string(id), "title": .string(title), "version": .int(1), "pinned": .bool(pinned), "project": .string("/work/" + id)])
        }
        var state = try XCTUnwrap(BrainState(snapshot: .object(["epoch": .string("e"), "seq": .int(1), "pages": .array([record("a", "Aa", pinned: false), record("b", "Zz", pinned: true)])])))
        XCTAssertEqual(state.pages.values.sorted(by: AgentPage.order).map(\.id), ["b", "a"])
        _ = state.apply(BrainEvent(seq: 2, type: "page.changed", data: record("a", "Aa", pinned: true)))
        XCTAssertEqual(state.pages.values.sorted(by: AgentPage.order).map(\.id), ["a", "b"])
        _ = state.apply(BrainEvent(seq: 3, type: "page.removed", data: .object(["id": .string("b")])))
        XCTAssertEqual(state.pages.keys.sorted(), ["a"])
    }

    func testAPageThatIsAnotherOneOrHoldsAKeyIsNotShown() throws {
        let html = "<p>hi", hash = SHA256.hash(data: Data(html.utf8)).map { String(format: "%02x", $0) }.joined()
        let shop = try page(["hash": .string(hash), "version": .int(3)])
        XCTAssertEqual(AgentPage.html(in: answer(html, version: 3), of: shop, version: 3), .success(html))
        XCTAssertThrowsError(try AgentPage.html(in: answer("<p>ho", version: 3), of: shop, version: 3).get())
        XCTAssertThrowsError(try AgentPage.html(in: answer(html, version: 2), of: shop, version: 3).get())
        XCTAssertEqual(AgentPage.html(in: answer("<p>old", version: 2), of: shop, version: 2), .success("<p>old"), "an earlier one stays readable")
        XCTAssertThrowsError(try AgentPage.html(in: answer("<script>const key='ghp_0123456789abcdefghij0123456789abcdef'</script>"), of: page(), version: 1).get()) {
            XCTAssertFalse($0.localizedDescription.contains("ghp_0123"))
        }
        XCTAssertEqual(shop.earlierVersions, [2, 1])
        XCTAssertEqual(try page(["version": .int(14)]).earlierVersions.count, AgentPage.versionsKept - 1)
    }

    // MARK: - The lock

    func testAPageGetsItselfAndItsDataAndNothingElse() {
        func ask(_ text: String, _ method: String? = "GET") -> PageLock.Request { PageLock.request(URL(string: text), method: method, of: id) }
        XCTAssertEqual(ask("tako-page://\(id)/"), .page)
        XCTAssertEqual(ask("tako-page://\(id)/data/orders.json"), .data("orders"))
        for bad in ["tako-page://other/", "tako-page://other/data/orders.json", "tako-page://\(id)", "tako-page://\(id)/x", "tako-page://\(id)/?x=1", "tako-page://\(id)/#x",
                    "tako-page://\(id)/data/orders.json?x=1", "tako-page://\(id)/data/../data/orders.json", "tako-page://\(id)/data/%6Frders.json", "tako-page://\(id)/data/Orders.json",
                    "tako-page://\(id)/data/.json", "tako-page://\(id)/data/a/b.json", "tako-page://\(id):80/", "tako-page://me@\(id)/", "https://\(id)/", "file:///etc/hosts"] {
            XCTAssertEqual(ask(bad), .nothing, bad)
        }
        XCTAssertEqual(ask("tako-page://\(id)/data/orders.json", "POST"), .nothing)
        XCTAssertEqual(ask("tako-page://\(id)/", "HEAD"), .nothing)
        XCTAssertEqual(PageLock.request(nil, method: nil, of: id), .nothing)
    }

    func testOnlyThePageItselfMayBeOpened() {
        XCTAssertTrue(PageLock.mayOpen(PageLock.address(id), isWholePage: true, id: id))
        XCTAssertFalse(PageLock.mayOpen(PageLock.address(id), isWholePage: false, id: id), "not in a frame")
        for bad in ["https://example.com/", "tako-page://other/", "tako-page://\(id)/data/orders.json", "tako-page://\(id)/?a", "about:blank", "data:text/html,x", "javascript:1", "mailto:a@b.c", "file:///"] {
            XCTAssertFalse(PageLock.mayOpen(URL(string: bad), isWholePage: true, id: id), bad)
        }
    }

    func testThePolicyComesBeforeAnythingOfThePage() throws {
        let text = String(decoding: PageLock.document("<!doctype html><html><head><meta http-equiv=\"Content-Security-Policy\" content=\"default-src *\">", id: id), as: UTF8.self)
        let policy = try XCTUnwrap(text.range(of: PageLock.policy(id))), own = try XCTUnwrap(text.range(of: "default-src *"))
        XCTAssertLessThan(policy.upperBound, own.lowerBound)
        XCTAssertTrue(PageLock.policy(id).hasPrefix("default-src 'none'; "))
        XCTAssertFalse(PageLock.policy(id).contains("*") || PageLock.policy(id).contains("http"))
        XCTAssertEqual(PageLock.headers(id, type: "text/html", length: 1)["Content-Security-Policy"], PageLock.policy(id))
    }

    func testTheRulesRefuseEverythingFirst() throws {
        let rules = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(PageLock.rules.utf8)) as? [[String: [String: String]]])
        XCTAssertEqual(rules.map { $0["action"]?["type"] }, ["block", "ignore-previous-rules", "ignore-previous-rules"])
        XCTAssertEqual(rules.map { $0["trigger"]?["url-filter"] }, [".*", "^tako-page://", "^data:"])
    }

    // MARK: - Sandtrout's bar

    func testTheBarSaysWhatIsMadeUpOldOrMissing() throws {
        let now = Date(timeIntervalSince1970: 10_000), shop = try page(["data": .array([.string("orders"), .string("site")])])
        func line(_ answers: [String: PageDataDesk.Answer]) -> (text: String, needsLook: Bool) { PageNews.line(shop, answers: answers, now: now) }
        let made = PageDataDesk.Answer(data: .int(1), isExample: true), good = PageDataDesk.Answer(data: .int(1), at: now - 120)
        let old = PageDataDesk.Answer(data: .int(1), at: now - 7_200, problem: "the source didn't answer in time")
        XCTAssertEqual(line(["orders": made, "site": made]).text, "Example numbers, none of them real")
        XCTAssertTrue(line(["orders": made, "site": good]).text.hasPrefix("Partly example"))
        XCTAssertEqual(line(["orders": good, "site": good]).text, "Updated 2 min ago")
        XCTAssertFalse(line(["orders": good]).needsLook)
        XCTAssertEqual(line(["orders": good, "site": old]).text, "Numbers from 2 h ago: the source didn't answer in time")
        XCTAssertEqual(line(["orders": .init(problem: "x")]).text, "No numbers: x")
        XCTAssertEqual(line(["other": made]).text, "Changed 2 h ago", "another page's data doesn't count")
    }
}
