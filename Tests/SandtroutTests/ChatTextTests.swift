import XCTest
@testable import Sandtrout

final class ChatTextTests: XCTestCase {
    func testListsHeadingsAndCodeAreTheirOwnParts() {
        let text = "## Done\nTwo **things**\nin one paragraph\n\n- first\n  goes on\n  - inner\n2. second\n\n```swift\nlet a = 1\n\n  let b = 2\n```\n> said\n---\nend"
        XCTAssertEqual(ChatBlock.blocks(of: text), [
            .heading("Done"), .paragraph("Two **things**\nin one paragraph"), .item(depth: 0, mark: "•", text: "first\ngoes on"), .item(depth: 1, mark: "•", text: "inner"),
            .item(depth: 0, mark: "2.", text: "second"), .code("let a = 1\n\n  let b = 2"), .quote("said"), .rule, .paragraph("end"),
        ])
    }

    func testTablesKeepTheirColumnsAndOpenCodeIsNotLost() {
        XCTAssertEqual(ChatBlock.blocks(of: "| a | b |\n|---|---|\n| 1 | 2 |\nafter"), [.code("| a | b |\n|---|---|\n| 1 | 2 |"), .paragraph("after")])
        XCTAssertEqual(ChatBlock.blocks(of: "```\nstill code"), [.code("still code")])
    }

    func testOrdinaryWordsStayWords() {
        for text in ["*Note* this", "#290 is merged", "3.5 times faster", "-5 degrees", "a - b", "2026. was long ago"] {
            XCTAssertEqual(ChatBlock.blocks(of: text), [.paragraph(text)], text)
        }
        XCTAssertEqual(ChatBlock.blocks(of: ""), [])
    }

    func testAQuestionIsShownOnlyWhole() throws {
        func question(_ options: String) throws -> BrainQuestion? {
            BrainQuestion(try JSONDecoder().decode(BrainJSON.self, from: Data(#"{"id":"q1","text":"Which fruit?","options":[\#(options)]}"#.utf8)))
        }
        let whole = try XCTUnwrap(question(#"{"key":1,"label":"Apple","detail":"Crisp"},{"key":2,"label":"Pear","detail":null}"#))
        XCTAssertEqual(whole.options.map(\.id), [1, 2])
        XCTAssertEqual(whole.options.map(\.detail), ["Crisp", nil])
        XCTAssertNil(try question(#"{"key":1,"label":"Apple"},{"label":"Pear"}"#))
        XCTAssertNil(BrainQuestion(nil))
        XCTAssertTrue(BrainCommand(.choose(agent: "a", question: "q1", option: 2)).isForNowOnly)
    }
}
