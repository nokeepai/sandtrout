import XCTest
@testable import Sandtrout

final class ScheduleWordsTests: XCTestCase {
    private let week = ScheduleClock.week
    private let workdays = ["mon", "tue", "wed", "thu", "fri"]

    private func read(_ words: String, _ projects: [String] = ["harbor", "harbor-web", "sandtrout"]) -> ScheduleWords {
        ScheduleWords(words, projects: projects, zone: "Europe/Berlin")
    }

    private func at(_ hour: Int, _ minute: Int = 0, _ days: [String]? = nil) -> ScheduleWhen {
        .clock(ScheduleClock(hour: hour, minute: minute, days: days ?? week, zone: "Europe/Berlin"))
    }

    func testTheMockupsSentence() {
        let words = read("Check harbor's checkout every morning at 9")
        XCTAssertEqual(words.when, at(9))
        XCTAssertEqual(words.brief, "Check harbor's checkout")
        XCTAssertEqual(words.projects, ["harbor"])
        XCTAssertFalse(words.isTimeAssumed)
        XCTAssertNil(words.problem)
        XCTAssertEqual(ScheduleWords.name(for: words.brief, project: "harbor", taken: []), "check-checkout")
    }

    func testClaudeAndCodex() {
        let atTheEnd = read("Every morning at 9, check the checkout with Codex")
        XCTAssertEqual(atTheEnd.kind, .codex)
        XCTAssertEqual(atTheEnd.brief, "Check the checkout with Codex") // it may be part of the task
        for (words, kind) in [("Check the checkout every morning at 9 with Codex", SessionKind.codex), ("Ask Codex to check the checkout every morning at 9", .codex),
                              ("Check the checkout every morning at 9 using Claude Code.", .claude), ("At 9 every morning, with Codex, check the checkout", .codex), ("have claude check the checkout every morning at 9", .claude)] {
            let read = read(words)
            XCTAssertEqual(read.kind, kind, words)
            XCTAssertEqual(read.when, at(9), words)
            XCTAssertEqual(read.brief.trimmingCharacters(in: ["."]).lowercased(), "check the checkout", words)
        }
        XCTAssertNil(read("Check that Codex still works every day at 9").kind)
    }

    func testTimesOfDay() {
        for (words, when) in [
            ("every day at 9", at(9)), ("every day at 9am", at(9)), ("every day at 9:30 pm", at(21, 30)), ("every day at 21:15", at(21, 15)),
            ("every evening at 7", at(19)), ("every night at 2", at(2)), ("every night at 11", at(23)), ("every night at 12", at(0)),
            ("every afternoon at 3", at(15)), ("every day at 6 in the evening", at(18)), ("every day at noon", at(12)), ("daily at midnight", at(0)),
            ("at 7 every day", at(7)), ("at 7:45 a.m. every weekday", at(7, 45, workdays)), ("each day at 12 am", at(0)), ("every day at 12pm", at(12)),
            ("every day, at 8 o'clock", at(8))
        ] {
            let read = read("Look at the orders " + words)
            XCTAssertEqual(read.when, when, words)
            XCTAssertEqual(read.brief, "Look at the orders", words)
            XCTAssertFalse(read.isTimeAssumed, words)
        }
        for (words, hour) in [("every morning", 9), ("every afternoon", 14), ("every evening", 18), ("nightly", 22), ("every day", 9), ("daily", 9)] {
            XCTAssertEqual(read("Look at the orders " + words).when, at(hour), words)
            XCTAssertTrue(read("Look at the orders " + words).isTimeAssumed, words)
        }
    }

    func testDays() {
        for (words, days) in [
            ("every Monday at 9", ["mon"]), ("every weekday at 9", workdays), ("on weekdays at 9", workdays), ("at 9 on weekends", ["sat", "sun"]),
            ("every Monday and Thursday at 9", ["mon", "thu"]), ("every tue, thu and sat at 9", ["tue", "thu", "sat"]), ("Monday to Friday at 9", workdays),
            ("every Sat-Mon at 9", ["mon", "sat", "sun"]), ("on Fridays at 9", ["fri"]), ("weekly on Sunday at 9", ["sun"]),
            ("every Monday and every Friday at 9", ["mon", "fri"]), ("Mondays and Wednesdays at 9", ["mon", "wed"]), ("every Tuesday morning at 9", ["tue"]), ("weekday mornings at 9", workdays)
        ] {
            let read = read("Look at the orders " + words)
            XCTAssertEqual(read.when, at(9, 0, days), words)
            XCTAssertEqual(read.brief, "Look at the orders", words)
        }
    }

    func testAgainAndAgain() {
        for (words, minutes) in [("every 15 minutes", 15), ("every hour", 60), ("hourly", 60), ("every two hours", 120), ("every half hour", 30), ("every half an hour", 30),
                                 ("every other day", 2_880), ("every 3 days", 4_320), ("every 90 min", 90), ("every week", 10_080), ("weekly", 10_080), ("every 2h", 120)] {
            let read = read("Look at the orders " + words)
            XCTAssertEqual(read.when, .every(minutes: minutes), words)
            XCTAssertEqual(read.brief, "Look at the orders", words)
        }
    }

    func testHowLong() {
        XCTAssertEqual(read("Look at the orders every day at 9, stop after 20 min").stopAfter, 20)
        XCTAssertEqual(read("Look at the orders every day at 9 and stop after half an hour").stopAfter, 30)
        XCTAssertEqual(read("Look at the orders every day at 9, at most 1 hour").stopAfter, 60)
        XCTAssertEqual(read("Look at the orders every day at 9 for at most 5 minutes each time").brief, "Look at the orders")
        XCTAssertEqual(read("Look at the orders every day at 9, stop after 15").stopAfter, 15)
        XCTAssertNil(read("Look at the orders every day at 9").stopAfter)
        XCTAssertNotNil(read("Look at the orders every day at 9, stop after 3 hours").problem)
    }

    /// Said, never guessed.
    func testWhatItCannotDo() {
        for words in ["tomorrow at 9", "on Monday at 9", "monthly", "every month", "twice a day", "every other Monday at 9", "on the first Monday of every month", "every day at 9 and 17",
                      "every day at 9 and at 5pm", "every hour on Mondays", "every hour between 9 and 17", "every 2 weeks on Monday", "every day at 25", "every week at 9",
                      "every day except Sunday at 9", "every 2 hours at 9", "every day at 7-8", "every day between 8 and 9", "every day at 1700", "every day until Friday at 9",
                      "every day starting tomorrow at 9", "every 5 minutes for 2 hours", "every day at 9 UTC", "every day at 9 Berlin time", "every hour at :15",
                      "at 9 every morning and at 5 every evening", "every day at 9 and every Friday at 10", "every 30 seconds", "every year", "three times a week"] {
            let read = read("Look at the orders " + words)
            XCTAssertNil(read.when, words)
            XCTAssertNotNil(read.problem, words)
        }
        let plain = read("Look at the orders")
        XCTAssertNil(plain.when)
        XCTAssertNil(plain.problem)
    }

    /// Words that only sound like a schedule stay with the task.
    func testTheTaskKeepsItsOwnWords() {
        for (words, brief) in [
            ("Send me the daily report every morning at 8", "Send me the daily report"),
            ("Every day at 9 check that the 7:30 job ran", "Check that the 7:30 job ran"),
            ("Every weekday at 8: list what changed in the last 24 hours", "List what changed in the last 24 hours"),
            ("Fix one lint warning every day at 9. Don't touch tests.", "Fix one lint warning. Don't touch tests."),
            ("Every hour read https://example.com/a?b=1 and tell me what's new", "Read https://example.com/a?b=1 and tell me what's new"),
            ("Run the weekly report every Monday at 10", "Run the weekly report"),
            ("Check every page every day at 9", "Check every page"),
            ("Every day at 9 check orders placed at 5pm", "Check orders placed at 5pm"),
            ("Once every two days look at the orders", "Look at the orders"),
            ("Check at most 5 orders every day at 9", "Check at most 5 orders")
        ] {
            XCTAssertEqual(read(words).brief, brief)
            XCTAssertNotNil(read(words).when, words)
            XCTAssertNil(read(words).problem, words)
        }
        XCTAssertEqual(read("Line one\nLine two every day at 9").brief, "Line one\nLine two")
    }

    /// Each was read wrongly once, without a word about it.
    func testWhatBelongsToTheTaskStaysThere() {
        for (words, brief, when) in [
            ("Look at 3 random orders every day", "Look at 3 random orders", at(9)), ("Look at 5 open pull requests every weekday", "Look at 5 open pull requests", at(9, 0, workdays)),
            ("Write about 5 customers every Monday", "Write about 5 customers", at(9, 0, ["mon"])), ("Every weekday 3 ideas for blog posts", "3 ideas for blog posts", at(9, 0, workdays)),
            ("Every Monday 10 new leads from the list", "10 new leads from the list", at(9, 0, ["mon"])),
            ("Check that the backup is at most 1 hour old every day at 9", "Check that the backup is at most 1 hour old", at(9)),
            ("Make sure no request takes more than 2 min every day at 9", "Make sure no request takes more than 2 min", at(9)),
            ("Compare Claude with Codex every day at 9", "Compare Claude with Codex", at(9)),
            ("Write a post about working with Claude every Monday at 9", "Write a post about working with Claude", at(9, 0, ["mon"])),
            ("Every Monday at 9 sum up the sales from Tuesday to Friday", "Sum up the sales from Tuesday to Friday", at(9, 0, ["mon"])),
            ("Every Friday at 17:00 plan the tasks for Mondays", "Plan the tasks for Mondays", at(17, 0, ["fri"])),
            ("Every day at 6 restart the server that runs on weekdays", "Restart the server that runs on weekdays", at(6)),
            ("Look at daily active users every day at 9", "Look at daily active users", at(9)), ("Look at the orders only on Mondays at 9", "Look at the orders", at(9, 0, ["mon"])),
            ("Every day at 9 list the users who were away for 30 days", "List the users who were away for 30 days", at(9))
        ] {
            let read = read(words)
            XCTAssertNil(read.problem, words)
            XCTAssertEqual(read.brief, brief)
            XCTAssertEqual(read.when, when, words)
            XCTAssertNil(read.stopAfter, words)
        }
        XCTAssertNil(read("Compare Claude with Codex every day at 9").kind)
        XCTAssertTrue(read("Look at 3 random orders every day").isTimeAssumed)
        XCTAssertNil(read("Look at daily active users").when)
        XCTAssertNil(read("Sum up the sales from Tuesday to Friday").when)
    }

    func testATimeInFrontNeedsNoAt() {
        for (words, time) in [("8pm every day check the shop", "20:00"), ("7am daily: check the shop", "07:00"), ("6:30 every weekday: check the shop", "06:30"),
                                      ("Noon every day check the shop", "12:00"), ("Everyday at 8 check the shop", "08:00"), ("Check the shop everyday at 8", "08:00")] {
            let found = read(words)
            guard case .clock(let clock) = found.when else { XCTFail(words); continue }
            XCTAssertEqual(clock.at, time, words)
            XCTAssertEqual(found.brief, "Check the shop", words)
            XCTAssertFalse(found.isTimeAssumed, words)
        }
        XCTAssertTrue(read("Look at 3 orders every day").isTimeAssumed)
    }

    func testAnotherTimeZoneOrAnExceptionIsRefused() {
        for words in ["every day at 9 Eastern", "every day at 9 Eastern check the shop", "every day at 9 New York time", "every day at 9 London time, check the shop",
                      "every day at 9 in London", "every hour but not at night", "every day around 7 check the shop",
                      "check the shop at 9 Central every day", "in the evening every day check the shop"] {
            XCTAssertNil(read(words).when, words)
            XCTAssertNotNil(read(words).problem, words)
        }
        XCTAssertNotNil(read("Every day at 9 Central Park report").when)
        XCTAssertNotNil(read("Every day at 9 check New York time zones").when)
    }

    func testWhatItDoesNotUnderstandIsNeverDropped() {
        for words in ["twice daily", "three times daily", "bi-weekly", "biweekly", "fortnightly", "every weekday except for Friday at 9", "every weekday apart from Friday at 9",
                      "every weekday, not Fridays, at 9", "every Monday at 9 and Thursday at 10", "every Monday at 9, Thursday at 10", "every day at 9 and Friday at 10",
                      "every day at 9 and again at 17", "every day at 9 then at 17", "every morning and evening", "every day in the morning and evening", "every day at 10 to 9",
                      "every day at 9 to 10", "every day at 9 or 10", "every day at 9, 12 and 15", "every day at half past 9", "every day at seven", "at seven every day",
                      "at half past 9 every day", "every hour in the morning", "every hour at night", "every hour during the day", "every hour from 9 to 5", "every 30 minutes on weekdays",
                      "every day at 9 for five days", "every day at 9 for the next month", "every day at 9 in January", "every day at 9 am and 5 pm", "at 9 and 17 every day",
                      "every Monday at 9 and every Friday at 10", "every day 9", "every 1.5 hours", "every day (at 17)", "every day (5 pm)",
                      "every day by 5 pm", "every Monday (and Thursday)", "every Monday at 9 (and Thursday)", "every Monday. Also on Thursday."] {
            let read = read("Look at the orders " + words)
            XCTAssertNil(read.when, words)
            XCTAssertNotNil(read.problem, words)
        }
        for words in ["Every day check orders placed at 5pm", "Every day look at the orders at 9", "At 9 look at the orders every day", "Every day at 9 look at the orders until Friday"] {
            XCTAssertNotNil(read(words).problem, words)
        }
    }

    func testProjects() {
        XCTAssertEqual(read("check harbor-web every day").projects, ["harbor-web"])
        XCTAssertEqual(read("check HarBor web every day").projects, ["harbor-web"])
        XCTAssertEqual(read("compare sandtrout with harbor every day").projects.sorted(), ["harbor", "sandtrout"])
        XCTAssertEqual(read("check the sandtroutyaki every day").projects, [])
    }

    func testNames() {
        let name = { ScheduleWords.name(for: $0, project: "harbor", taken: ["shrink-css", "shrink-css-2"]) }
        XCTAssertEqual(name("Shrink the CSS"), "shrink-css-3")
        XCTAssertEqual(name("Prüfe die Bänder"), "prufe-die-bander")
        XCTAssertEqual(name("日本語"), "task")
        XCTAssertEqual(name("42 things to check"), "things-check")
        for brief in ["", "???", String(repeating: "x", count: 300), "Check harbor"] { XCTAssertTrue(ScheduleCommand.isValidName(name(brief)), brief) }
    }

    func testWhatTheOwnerReadsAndTheServerGets() {
        let english = Locale(identifier: "en_GB")
        XCTAssertEqual(at(9).text(locale: english, zoneHere: "Europe/Berlin"), "Every day at 09:00")
        XCTAssertEqual(at(9, 30, workdays).text(locale: english, zoneHere: "Asia/Tokyo"), "Monday to Friday at 09:30 (Europe/Berlin)")
        XCTAssertEqual(ScheduleWhen.every(minutes: 120).text(), "Every 2 hours")
        XCTAssertEqual(at(9, 5, ["sun", "mon"]).json, .object(["at": .string("09:05"), "days": .array([.string("mon"), .string("sun")]), "zone": .string("Europe/Berlin")]))
        XCTAssertEqual(ScheduleWhen.every(minutes: 60).json, .object(["every_minutes": .int(60)]))
        XCTAssertEqual(ScheduleClock.known("Asia/Calcutta"), "Asia/Kolkata")
        XCTAssertEqual(ScheduleClock.known("Asia/Tokyo"), "Asia/Tokyo")
    }
}
