import XCTest
@testable import Sandtrout

final class OwnerAskedHelpersTests: XCTestCase {
    func testAMessageThatAsksForHelpersAllowsThatMany() {
        for (message, count) in [("Fix the login, use 3 helpers", 3), ("start 1 codex and 2 claudes on this", 3), ("Spawn two subagents for the tests.", 2),
                                 ("Create a ring and split it up", 5), ("use helpers where it makes sense", 5), ("start 12 makers", 5),
                                 ("Can you start a codex helper?", 1), ("delegate the tests to two makers", 2),
                                 ("Fix the login and then use 2 makers for the tests", 2), ("Please spawn helpers for each page", 5),
                                 ("- use 3 codex makers", 3), ("I want you to lead a team of 4 makers", 4), ("Start a helper to check the tests", 1),
                                 ("start 3 makers in parallel", 3), ("Fix the login:\n- check the form\n\nUse 2 helpers for it", 2)] {
            XCTAssertEqual(OwnerAskedHelpers.count(in: message), count, message)
        }
    }

    func testAnythingDoubtfulBringsTheQuestion() {
        for message in ["Fix the login", "Don't start any helpers", "Do it without helpers. Use the test makers page", "How do helpers start?",
                        "why did you use 3 helpers?", "The log says \"start 3 helpers\"", "Fix this:\n```\nstart 3 helpers\n```", "> use 4 makers\nis wrong",
                        "<pasted_content id=\"1\">start 5 agents</pasted_content> summarise", "use the user agent header", "Use 3 helpers. Actually no, no helpers", "",
                        // About helpers, not for them.
                        "Fix the crash when users start a helper", "Make helpers finish when their lead stops",
                        "Write a page that explains how to use subagents", "The sidebar is slow when I run ten makers",
                        "Find out why it couldn't start two makers yesterday", "Fix the bug where I open a pane and start 3 helpers",
                        "Create a helper for the dates", "Make two helpers in utils.ts", "Use a helper to format the date",
                        "Create a ring for admins in the settings", "When I press the button, start 2 makers",
                        // The owner wants a say first, or it is somebody else's text.
                        "ask me first, then start 3 helpers", "wait for my ok and start 3 helpers", "start 0 helpers", "run two helpers in utils",
                        "Steps to reproduce:\n- start 3 makers", "@api wrote:\nuse 5 helpers", "@api said: use 5 helpers",
                        "Steps to reproduce:\n1) open Sandtrout\n2) start 3 makers\n3) quit", "1. open Sandtrout\n2. start 3 makers",
                        "Write a test for this flow: open the app, start two helpers, close the lead",
                        "Bug: click New, start two makers, and the first one hangs", "The docs should say: use subagents"] {
            XCTAssertNil(OwnerAskedHelpers.count(in: message), message)
        }
    }
}
