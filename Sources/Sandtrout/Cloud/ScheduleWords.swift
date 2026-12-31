import Foundation

/// Reads "Check harbor's checkout every morning at 9" into a task. It only knows fixed phrases: what it
/// can't place it says, and never guesses in silence. The owner sees the result before anything is made.
struct ScheduleWords: Equatable {
    /// What the agent is told: the words without the schedule.
    private(set) var brief = ""
    private(set) var when: ScheduleWhen?
    /// The words named no time of day, so this is Sandtrout's own.
    private(set) var isTimeAssumed = false
    private(set) var stopAfter: Int?
    private(set) var kind: SessionKind?
    /// The projects the words name. More than one: the owner has to say which.
    private(set) var projects: [String] = []
    /// Why there is no `when`, or why a limit can't be.
    private(set) var problem: String?

    /// Stands where a repeat was, so that a time next to it is known to belong to it.
    private static let mark = "\u{1}"

    init(_ words: String, projects names: [String] = [], zone: String = ScheduleClock.zoneHere) {
        var text = words.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{a0}", with: " ").replacingOccurrences(of: Self.mark, with: "")
        projects = Self.named(names, in: text)
        // Often written as one word. "Our everyday checks" stays.
        _ = Self.take(#"(?:^everyday\b|(?<!the )(?<!our )(?<!my )\beveryday\b(?= *(?:$|[,.;:!]|(?:at|@|around|about|in|on|with|using|stop|for|and|then)\b|\d)))"#, from: &text, leaving: "every day")
        readWhen(&text, zone: zone)
        text = Self.tidy(text)
        readKind(&text)
        brief = Self.tidy(text)
    }

    // MARK: - How long

    /// Only where it stands for itself: beside the schedule, after a comma, or first. "At most 1 hour old" is part of the task.
    private mutating func readLimit(_ text: inout String) {
        let end = "(?: each time| per run| each run)?(?= *(?:$|[,.;:!\n]|\(Self.mark)| and\\b| then\\b| with\\b| using\\b))"
        let stop = #"(?:and )?(?:then )?(?:stop|end|quit)(?: it)? after "#, most = #"(?:and )?(?:for )?(?:at most|no more than|max(?:imum)?) (?:of )?"#
        let amount = #"(?:(\d{1,4}|an?|half an)(?: ?(minutes?|mins?|m|hours?|hrs?|h)\b)?)"#
        for lead in ["\(Self.mark)[ ,]*(?:\(stop)|\(most))", "(?:^|[,.;] ?)(?:\(stop)|\(most))", #"\b(?:and|then) (?:stop|end|quit)(?: it)? after "#] {
            let replacement = lead.hasPrefix(Self.mark) ? Self.mark : " "
            guard let found = Self.take(lead + amount + end, from: &text, leaving: replacement) else { continue }
            let count = found[1].lowercased()
            return setLimit(count == "half an" ? 30 : (Int(count) ?? 1) * (found[2].lowercased().hasPrefix("h") ? 60 : 1))
        }
    }

    private mutating func setLimit(_ minutes: Int) {
        if (1...60).contains(minutes) { stopAfter = minutes } else { problem = "A run can take from 1 to 60 minutes." }
    }

    // MARK: - When

    private static let day = "(?:mon(?:day)?|tue(?:s(?:day)?)?|wed(?:nesday)?|thu(?:r(?:s(?:day)?)?)?|fri(?:day)?|sat(?:urday)?|sun(?:day)?)"
    private static let part = "(morning|afternoon|evening|night)"
    private static let between = "(?: ?, ?(?:and )?| and | ?& ?)"
    private static let numbers = ["two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "eight": 8, "ten": 10, "twelve": 12, "fifteen": 15, "twenty": 20, "thirty": 30, "other": 2, "second": 2]

    private struct Repeat {
        var days: [String] = []
        var part: String?
        var minutes: Int?
        /// "every week", which still needs its day when a time is named.
        var isWeekly = false
    }

    private mutating func readWhen(_ text: inout String, zone: String) {
        if let why = Self.impossible(text) { return problem = why }
        guard let found = Self.takeRepeat(&text) else {
            readLimit(&text)
            problem = problem ?? (Self.has(#"\b(?:every|each|daily|weekly|hourly|nightly|tomorrow|tonight|once|monthly|yearly|twice|times a|(?:on|next) "# + Self.day + #")\b"#, in: text)
                ? "Sandtrout can repeat a task every few minutes or hours, every day, or on days of the week, like “every Monday at 9”." : nil)
            return
        }
        let beside = text
        let time: (hour: Int, minute: Int)?
        do { time = try Self.takeTime(&text, part: found.part) } catch let wrong as Wrong { return problem = wrong.why } catch { return }
        _ = Self.take("\\b(?:once|only) +(?=" + Self.mark + ")", from: &text, leaving: "")
        if let named = Self.take(Self.mark + #"[ ,]*(?:with|using|by) (claude|codex)(?: code)?(?= *(?:$|[,.;:!]|"# + Self.mark + "))", from: &text) {
            kind = SessionKind(rawValue: named[1].lowercased())
        }
        readLimit(&text)
        guard problem == nil else { return }
        if let why = Self.leftOver(text) ?? (found.minutes == nil && time == nil ? Self.timeElsewhere(text) : nil) { return problem = why }
        if let minutes = found.minutes, !found.isWeekly || time == nil {
            // The scheduler counts minutes from the last run, so no hours or days can go with them.
            guard time == nil || beside == text else {
                return problem = "\(ScheduleWhen.interval(minutes)) can’t have a time of day as well. Say “every day at 9” or name the days."
            }
            guard (1...525_600).contains(minutes) else { return problem = "A task can repeat after 1 minute up to a year." }
            return when = .every(minutes: minutes)
        }
        guard !found.days.isEmpty else { return problem = "Which day of the week? Say “every Monday at 9”." }
        let usual = ["morning": 9, "afternoon": 14, "evening": 18, "night": 22]
        isTimeAssumed = time == nil
        when = .clock(ScheduleClock(hour: time?.hour ?? usual[found.part ?? ""] ?? 9, minute: time?.minute ?? 0, days: found.days, zone: zone))
    }

    /// Things people say that no schedule here can do. Caught first, as part of them reads like one that can.
    private static func impossible(_ text: String) -> String? {
        let once = "Sandtrout repeats by the week at most: on days like “every Monday at 9”."
        if has(#"\b(?:every|each) (?:other|second|third|fourth|first|last|2nd|3rd|4th|1st|\d+(?:st|nd|rd|th)) "# + day + #"\b"#, in: text) { return once }
        if has(#"\b(?:first|last|\d{1,2}(?:st|nd|rd|th))\b[\w ]{0,20}\bof (?:the|every|each) month\b"#, in: text) { return once }
        if has(#"\bevery (?:other|second|\d+|two|three|four) weeks?,? on\b"#, in: text) { return once }
        let times = #"\b(?:twice|thrice|(?:two|three|four|five|six|\d+) ?(?:times|x))(?: an?| per| every| each)? ?(?:day|daily|week|month|hour)"#
        if has(times + #"|\b(?:bi|semi)[- ]?(?:daily|weekly|monthly|annual)|\bfortnight"#, in: text) { return "Sandtrout runs a task once at each time you name. Say “every day at 9” or “every 12 hours”, and make a second task for another time." }
        let but = #"\b(?:except|but not|excluding|apart from|other than|without|besides|not|skip(?:ping)?)(?: for)?(?: on)? (?:"#
        if has(but + day + #"s?|weekends?|week ?days?|holidays?)\b"#, in: text) { return "Name the days it should run, like “every Monday, Tuesday and Friday at 9”." }
        return nil
    }

    /// What still stands beside the schedule and would change it. Left in the task, the owner would think it counts.
    private static func leftOver(_ text: String) -> String? {
        if has(#"\b(?:every|each) (?:\d+ ?|other |second )?(?:day|morning|afternoon|evening|night|week|weekend|week ?day|month|hour|minute|min|"# + day + #")s?\b"#, in: text) {
            return "This names two schedules. Make one task for each."
        }
        let after = mark + #"[ ,(]*(?:(?:and|or|then|plus|also|but|only|again|on|&)\b[ ,]*)*"#
        let unit = "(?:min(?:ute)?|hour|day|week|month|year)s?"
        if has(after + #"(?:until|till|starting|beginning|from (?:today|tomorrow|next|now)|for (?:\w+ ){0,3}"# + unit + #")\b"#, in: text)
            || has(#"\b(?:until|till|starting|beginning)(?: on)? (?:"# + day + #"|today|tomorrow|tonight|next \w+|the end[\w ]*|"# + month + #"[\w ]*)[ .!]*$"#, in: text) {
            return "A task starts right away and repeats until you pause it. For how long one run may take, say “stop after 10 min”."
        }
        if let odd = besideTheSchedule(after, in: text) {
            return "Sandtrout doesn’t understand “\(tidy(odd).lowercased())” beside the schedule. Say it like “every Monday and Thursday at 17:00”, with one time for each task."
        }
        return namesZone(text) ? "Times are in this Mac’s time zone. Leave the zone out." : nil
    }

    private static let cities = Set(TimeZone.knownTimeZoneIdentifiers.compactMap { $0.split(separator: "/").last?.replacingOccurrences(of: "_", with: " ").lowercased() })

    /// "at 9 Eastern", "at 9 New York time", "at 9 in London". Not "at 9 Central Park report".
    private static func namesZone(_ text: String) -> Bool {
        let region = "(?:eastern|central|pacific|mountain)(?: (?:standard|daylight|european|summer))*", end = " *(?:$|[,.;:!)])"
        if has(mark + #" ?\(?(?:(?:utc|gmt|[ecmp][sd]?t|ces?t|bst|ist|jst)\b|"# + region + "(?: time\\b|" + end + "|(?-i: [a-z])))", in: text) { return true }
        // Up to three words, as in "Ho Chi Minh".
        return (1...3).contains { count in
            let words = #"((?:[^\s,.;:!()]+ ?){"# + String(count) + "})"
            return groups(mark + #" ?\(?(?:in )?"# + words + "(?<= )time\\b", in: text).map { cities.contains(tidy($0[1]).lowercased()) } == true
                || groups(mark + #" ?\(?(?:in )?"# + words + end, in: text).map { cities.contains(tidy($0[1]).lowercased()) } == true
        }
    }

    private static let month = "(?:january|february|march|april|may|june|july|august|september|october|november|december)"

    /// Days, times and limits that stand right beside the schedule and that nothing here has read.
    private static func besideTheSchedule(_ after: String, in text: String) -> String? {
        let days = "(?:\(day)s?|week ?days?|weekends?)", parts = "(?:mornings?|afternoons?|evenings?|nights?|noon|midday|midnight)"
        let word = "(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)"
        return [
            after + "(?:\(days)|\(parts))\\b[^,.;]{0,12}",
            mark + #"[ ,(]*(?:(?:and|or|then|plus|also)[ ,]*)*(?:again|twice)\b[^,.;]{0,12}"#,
            mark + "[ .(]*also (?:on |at )?(?:\(days)|\(parts)|\\d)[^,.;]{0,12}",
            // What is left of a time: "9, 12 and 15", "10 to 9", "half past 9", "at seven", "9 or 10".
            mark + #"[ ,(]*(?:and|or|then|to|past|plus|&|-|–)[ ,]*(?:at )?(?:\d|"# + word + #"[ .!]*$)[^,.;]{0,8}"#,
            mark + #"[ ,(]*\d{1,2}(?::\d{2}| ?[ap]\.?m\b|[ .!]*$|(?: ?[,&]| and| or| to| ?[-–])+ ?\d)[^,.;]{0,8}"#,
            after + #"(?:at\b|half past|quarter (?:to|past))[^,.;]{0,12}"#,
            after + #"(?:by \d|from|between|during|overnight|through(?:out)?|within|before|after|past|except|unless|not|never)\b[^,.;]{0,16}"#,
            after + "in (?:the )?(?:\(parts)|day|\(month)|spring|summer|autumn|winter|office)\\b",
            "\\b\(days)(?:[ ,]*(?:and|or|to|only))?[ ,]*(?=\(mark))",
            "\\bat (?:\(word)|half past \\S+|\\S+ (?:to|past) \\S+)[ ,]*(?=\(mark))",
            "\\b(?:in the|at) \(parts)[ ,]*(?=\(mark))",
            "\\bat \\S+(?:,| and| or) ?(?:at )?\\d\\S*[ ,]*(?=\(mark))"
        ].lazy.compactMap { groups($0, in: text)?.first }.first
    }

    /// A time that could be the task's or the schedule's: "every day check the orders at 5 pm". Only the owner knows.
    private static func timeElsewhere(_ text: String) -> String? {
        let clear = #"\b(?:at|around|about|@) ?(?:\d{1,2}(?:[:.h]\d{2}|h\b| ?[ap]\.?m\b| ?o'?clock)|noon|midday|midnight)"#
        guard has(clear, in: text) || has(#"\bat \d{1,2}(?= *(?:$|[,.;:!]))|^at \d{1,2}\b"#, in: text)
            || has(mark + #"[ ,]*(?:around|about) \d|\bat \d{1,2} (?:eastern|central|pacific|mountain|[ecmp][sd]?t|utc|gmt)\b"#, in: text) else { return nil }
        return "When should it run? Put the time right beside the days, like “every day at 17:00”."
    }

    private static func takeRepeat(_ text: inout String) -> Repeat? {
        var found = Repeat()
        // "every Monday and every Thursday" are two, and one schedule.
        while let days = takeDays(&text, more: !found.days.isEmpty) {
            found.days += days.days
            found.part = found.part ?? days.part
        }
        if !found.days.isEmpty {
            // Only beside the day: "the weekly report" is part of the task.
            if take(#"\b(?:every week|each week|weekly),?(?: on)? *"# + mark, from: &text) == nil { _ = take(mark + #",? *(?:every week|each week|weekly)\b"#, from: &text) }
            return found
        }
        if let match = take(#"\b(?:every|each) (?:single )?(?:day|"# + part + #")(?: of the week)?\b(?: in the "# + part + ")?", from: &text) {
            return Repeat(days: ScheduleClock.week, part: match.dropFirst().first { !$0.isEmpty }?.lowercased())
        }
        if let often = takeInterval(&text) { return often }
        // "daily active users" says nothing about when, so nothing of the task may follow.
        let alone = #"(?= *(?:$|[,.;:!]|(?:at|@|on|with|using|stop|for|and|then)\b|\d))"#
        if let match = take(#"(?<!\bthe )(?<!\ba )(?<!\bour )(?<!\bmy )(?<!'s )\b(daily|once a day|nightly|hourly|once an hour|weekly|once a week)\b"# + alone, from: &text) {
            switch match[1].lowercased() {
            case "hourly", "once an hour": return Repeat(minutes: 60)
            case "weekly", "once a week": return Repeat(minutes: 10_080, isWeekly: true)
            case "nightly": return Repeat(days: ScheduleClock.week, part: "night")
            default: return Repeat(days: ScheduleClock.week)
            }
        }
        return takeBareDays(&text).map { Repeat(days: $0.days, part: $0.part) }
    }

    private static let workdays = "(?:week ?day|work(?:ing)? ?day|business day)"
    private static let span = "(\(day))s? ?(?:-|–|to|through|until|till) ?(\(day))s?"

    /// Days with "every" or "weekly" before them. `more`: only those joined to the ones just read.
    private static func takeDays(_ text: inout String, more: Bool = false) -> (days: [String], part: String?)? {
        let every = (more ? mark + "(?:,? and |, ?| ?& ?)" : #"\b"#) + "(?:every|each) "
        let then = #"\b(?: "# + part + "s?)?"
        if let match = take(every + span + then, from: &text), let days = days(from: match[1], to: match[2]) { return (days, partOf(match[3])) }
        if let match = take(every + workdays + "s?" + then, from: &text) { return (Array(ScheduleClock.week.prefix(5)), partOf(match[1])) }
        if let match = take(every + "weekends?" + then, from: &text) { return (["sat", "sun"], partOf(match[1])) }
        let list = "(\(day)s?(?:\(between)(?:on )?\(day)s?)*)"
        let weekly = #"\b(?:every week|each week|weekly|once a week),? on "# + list
        for pattern in more ? [every + list] : [every + list, weekly] {
            if let match = take(pattern + then, from: &text) { return (daysIn(match[1]), partOf(match[2])) }
        }
        return nil
    }

    /// "Mondays at 9", "Monday to Friday at 9", "on weekdays". Tasks speak of days too, so without a time beside
    /// them they count only at the start, or with "on" at the end.
    private static func takeBareDays(_ text: inout String) -> (days: [String], part: String?)? {
        let then = #"\b(?: "# + part + "s?)?"
        let plural = "((?:\(day)s?\(between))*(?:mon|tues|wednes|thurs|fri|satur|sun)days(?:\(between)\(day)s?)*)"
        let kinds: [(String, ([String]) -> (days: [String], part: String?)?)] = [
            ("(?:on |from )?" + span + then, { match in days(from: match[1], to: match[2]).map { ($0, partOf(match[3])) } }),
            ("(?:on )?" + workdays + "s" + then, { (Array(ScheduleClock.week.prefix(5)), partOf($0[1])) }),
            ("(?:on )?" + workdays + " " + part + "s", { (Array(ScheduleClock.week.prefix(5)), partOf($0[1])) }),
            ("(?:(?:on|at) )?weekends" + then, { (["sat", "sun"], partOf($0[1])) }),
            ("(?:on )?" + plural + then, { (daysIn($0[1]), partOf($0[2])) })
        ]
        for (pattern, read) in kinds {
            var rest = text
            guard let match = take(#"\b"# + pattern, from: &rest), let found = read(match) else { continue }
            let isAtEnd = match[0].lowercased().hasPrefix("on ") && has(mark + #" *(?:$|[,.;:!])"#, in: rest)
            guard isAtEnd || rest.hasPrefix(mark) || (try? takeTime(&rest, part: nil)) != nil else { continue }
            rest = text
            _ = take(#"\b"# + pattern, from: &rest)
            text = rest
            return found
        }
        return nil
    }

    private static func partOf(_ word: String) -> String? { word.isEmpty ? nil : word.lowercased() }

    private static func daysIn(_ list: String) -> [String] { matches(day, in: list).compactMap(index).map { ScheduleClock.week[$0] } }

    private static func days(from first: String, to last: String) -> [String]? {
        guard let from = index(first), let to = index(last) else { return nil }
        return (from <= to ? Array(from...to) : Array(from...6) + Array(0...to)).map { ScheduleClock.week[$0] }
    }

    private static func takeInterval(_ text: inout String) -> Repeat? {
        if take(#"\b(?:every|each) half(?: an)?[ -]hour\b"#, from: &text) != nil { return Repeat(minutes: 30) }
        if take(#"\b(?:every|each) quarter(?: of an)?[ -]hour\b"#, from: &text) != nil { return Repeat(minutes: 15) }
        guard let match = take(#"\b(?:every|each) (?:(\d{1,6}|"# + numbers.keys.sorted().joined(separator: "|") + #") ?)?(minute|min|hour|hr|h|day|week)s?\b"#, from: &text) else { return nil }
        let size = ["m": 1, "h": 60, "d": 1_440, "w": 10_080][match[2].lowercased().prefix(1)] ?? 1
        let count = match[1].isEmpty ? 1 : Int(match[1]) ?? numbers[match[1].lowercased()] ?? 1
        if size == 1_440, count == 1 { return Repeat(days: ScheduleClock.week) }
        return Repeat(minutes: count * size, isWeekly: size * count == 10_080)
    }

    private static func index(_ name: String) -> Int? { ScheduleClock.week.firstIndex(of: String(name.lowercased().prefix(3))) }

    // MARK: - The time of day

    private struct Wrong: Error { let why: String }
    private static let time = #"(?:(\d{1,2})(?:[:.h](\d{2})|h)?(?: ?([ap])\.?m\b\.?| ?o'?clock\b)?|(noon|midday|midnight))(?!\d|:\d|%| ?[-–] ?\d)(?: (?:in the|at) "# + part + ")?"

    /// Only the time beside the repeat is the schedule's. A bare number there needs "at": "every Monday 10 new
    /// leads" is about ten leads.
    private static func takeTime(_ text: inout String, part given: String?) throws -> (hour: Int, minute: Int)? {
        let plain = #"(?! (?:random|different|times|places|of)\b)"#
        let clear = #"(?=\d{1,2}(?:[:.h]\d{2}|h\b| ?[ap]\.?m\b| ?o'?clock)|noon|midday|midnight)"#
        let after = mark + "[ ,]*", at = "(?:at|@) ?", about = "(?:around|about) "
        for pattern in [after + at + time + plain, after + "(?:\(about))?" + clear + time, after + about + time + "(?= *(?:$|[,.;:!]))",
                        #"\b"# + at + time + "[ ,]*" + mark, #"\b"# + about + clear + time + "[ ,]*" + mark,
                        // "8pm every day", without "at".
                        #"(?<!before )(?<!after )(?<!until )(?<!by )\b(?=\d{1,2}(?::\d{2}| ?[ap]\.?m\b)|noon|midday|midnight)"# + time + "[ ,]*" + mark] {
            if let match = take(pattern, from: &text) { return try clock(match, part: given) }
        }
        return nil
    }

    private static func clock(_ match: [String], part given: String?) throws -> (hour: Int, minute: Int) {
        if !match[4].isEmpty { return (match[4].lowercased() == "midnight" ? 0 : 12, 0) }
        let minute = Int(match[2]) ?? 0, half = match[3].lowercased()
        var hour = Int(match[1]) ?? 0
        guard hour < 24, minute < 60, half.isEmpty || (1...12).contains(hour) else { throw Wrong(why: "\(match[1])\(match[2].isEmpty ? "" : ":" + match[2]) isn’t a time of day.") }
        if !half.isEmpty { return (hour % 12 + (half == "p" ? 12 : 0), minute) }
        guard (1...12).contains(hour) else { return (hour, minute) }
        switch match[5].isEmpty ? given : match[5].lowercased() {
        case "afternoon": hour = hour % 12 + 12
        case "evening": hour = hour == 12 ? 0 : hour + 12
        case "night": hour = hour == 12 ? 0 : hour > 5 ? hour + 12 : hour
        default: break
        }
        return (hour, minute)
    }

    // MARK: - Who and where

    /// In front, as "ask Codex to", it is no part of the task. At the end it may be ("compare it with Codex"),
    /// so the words stay, and two names there say nothing.
    private mutating func readKind(_ text: inout String) {
        guard kind == nil else { return }
        for pattern in [#"^(?:with|using) (claude|codex)(?: code)?,? "#, #"^(?:please )?(?:ask|let|have|tell|use) (claude|codex)(?: code)?(?: to)? "#] {
            if let match = Self.take(pattern, from: &text, leaving: "") { return kind = SessionKind(rawValue: match[1].lowercased()) }
        }
        guard Set(Self.matches("(?:claude|codex)", in: text).map { $0.lowercased() }).count == 1 else { return }
        kind = Self.groups(#"\b(?:with|using|by) (claude|codex)(?: code)?[ .!]*$"#, in: text).flatMap { SessionKind(rawValue: $0[1].lowercased()) }
    }

    /// The longest name wins where two share a place: "harbor-web" isn't also "harbor".
    private static func named(_ names: [String], in text: String) -> [String] {
        var rest = text, found: [String] = []
        for name in Set(names).sorted(by: { ($0.count, $1) > ($1.count, $0) }) {
            let words = name.components(separatedBy: CharacterSet(charactersIn: "-_. ")).filter { !$0.isEmpty }.map(NSRegularExpression.escapedPattern(for:))
            guard !words.isEmpty, take(#"(?<![\w-])"# + words.joined(separator: "[-_. ]?") + #"(?![\w-])"#, from: &rest) != nil else { continue }
            found.append(name)
        }
        return found
    }

    // MARK: - A name

    private static let small: Set<String> = ["a", "an", "the", "and", "or", "of", "to", "for", "in", "on", "at", "my", "our", "if", "is", "are", "that", "whether", "with",
                                             "please", "all", "any", "every", "from", "it", "its", "s", "me", "then", "by", "as", "be"]

    /// "check-checkout" for "Check harbor's checkout" in harbor. The scheduler takes a-z, 0-9 and dashes, up to 48.
    static func name(for brief: String, project: String?, taken: Set<String>) -> String {
        let plain = { (text: String) -> [String] in
            text.replacingOccurrences(of: "'s", with: "").folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en"))
                .lowercased().unicodeScalars.split { !($0.isASCII && CharacterSet.alphanumerics.contains($0)) }.map { String(String.UnicodeScalarView($0)) }
        }
        let all = plain(brief).filter { !small.contains($0) }, own = Set(plain(project ?? ""))
        let without = all.filter { !own.contains($0) }
        var words = Array((without.count > 1 ? without : all).drop { $0.first?.isNumber == true }.prefix(4))
        while words.count > 1, words.joined(separator: "-").count > 40 { words.removeLast() }
        let base = words.isEmpty ? "task" : String(words.joined(separator: "-").prefix(40))
        guard taken.contains(base) else { return base }
        return (2...).lazy.map { "\(base)-\($0)" }.first { !taken.contains($0) } ?? base
    }

    // MARK: - Matching

    private static func expression(_ pattern: String) -> NSRegularExpression? { try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) }

    private static func has(_ pattern: String, in text: String) -> Bool { text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }

    private static func matches(_ pattern: String, in text: String) -> [String] {
        (expression(#"\b"# + pattern)?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    /// The first match and its groups, empty where a group had nothing.
    private static func groups(_ pattern: String, in text: String) -> [String]? {
        guard let match = expression(pattern)?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
    }

    private static func take(_ pattern: String, from text: inout String, leaving rest: String = mark) -> [String]? {
        guard let found = groups(pattern, in: text), let range = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { return nil }
        text.replaceSubrange(range, with: rest)
        return found
    }

    private static func tidy(_ text: String) -> String {
        var text = text.replacingOccurrences(of: mark, with: " ")
        for (pattern, with) in [("[ \t]+", " "), (" +([,.;:!?])", "$1"), (#"^(?:[\s,;:.–-]|and |then )+"#, ""), (#"(?:[\s,;:–-]| and| then)+$"#, ""), (#"[,;:–-]+([.!?])$"#, "$1")] {
            text = text.replacingOccurrences(of: pattern, with: with, options: [.regularExpression, .caseInsensitive])
        }
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}
