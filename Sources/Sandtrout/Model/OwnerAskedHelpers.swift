import Foundation

/// Whether the owner's own message asks for helpers, so a few can start without a second question.
/// It stands for a yes, so it reads narrowly: a doubtful message only means that the question comes.
enum OwnerAskedHelpers {
    /// The most that start on the owner's message alone.
    static let mostUnasked = 5

    /// How many helpers `message` allows, at most `mostUnasked`; nil when it asks for none.
    static func count(in message: String) -> Int? {
        let clauses = clauses(of: ownWords(message))
        // One "no helpers" anywhere outweighs the rest.
        guard !clauses.contains(where: { matches(refusal, $0) }) else { return nil }
        let asking = clauses.filter(isOrder)
        guard !asking.isEmpty else { return nil }
        let named = asking.compactMap(number).max()
        guard named != 0, !clauses.contains(where: { matches(askFirst, $0) }) else { return nil }
        return min(named ?? mostUnasked, mostUnasked)
    }

    // rebrand:keep-start: the owner may type the old words or the new ones, and both must count.
    private static let workers = "(?:sub-?agents?|helpers?|agents|makers|(?:claudes?|codex(?:es)?|agys?)(?: (?:agents?|makers?))?)"
    private static let amount = "(?:\\d{1,3}|an?|one|two|three|four|five|six|seven|eight|nine|ten|some|a few|several|a couple of|a group of|a ring of|a team of|your own|more|parallel)"
    /// Where an order may begin: a clause, or a part of one after a comma or "and".
    private static let opening = "(?:^|, |\\band |\\bthen )(?:[-*•] |\\d{1,2}\\) |ok |okay |now |also |just |please |and |then |to do this |for this |can you |could you |would you |will you |you can |you may |you should "
        + "|i want you to |i'd like you to |i would like you to |feel free to |go ahead and |let's )*"
    private static let end = "(?=$|,| in (?:parallel|the background|a group|a ring)\\b| (?:to|for|on|with|and|at|where|when|if|as|that|who|so|this|here|now|please|each|per)\\b)"
    /// Helpers as what the order is about. "Make helpers finish" and "create a helper for dates" are
    /// about code; so a bare "helpers" counts only where nothing but the order can be meant.
    private static let request = opening + "(?:"
        + "(?:start|spawn|launch|run|get|spin up|bring in|use|delegate(?: \\w+){0,4} to|split(?: \\w+){0,5} (?:between|among|across)) (?:up to )?"
        + "(?!a helper\\b|one helper\\b)(?:\(amount) ){1,3}(?:\\w+ ){0,2}?\(workers)\(end)"
        + "|(?:start|spawn|launch|spin up|bring in) (?:a|one) helper\(end)"
        + "|(?:start|spawn|launch|spin up|bring in|delegate(?: \\w+){0,4} to) (?:helpers|sub-?agents)\(end)"
        + "|use (?:helpers|sub-?agents)(?=$|,| (?:where|when|if|as)\\b)"
        + "|(?:create|make|form|start|lead|use) (?:a|your own) (?:group|ring|team)(?: of (?:\(amount) )?(?:\\w+ )?\(workers)\(end)| and (?:split|share|divide|delegate)\\b)"
        + "|(?:create|make|form|start|lead|use) your own (?:group|ring|team)\(end))"
    /// Before a later part of a clause, these say that somebody else does what follows.
    private static let story = "\\b(?:when|where|that|which|who|whose|if|how|why|what|so|because|after|before|until|while|whenever|users?|people|they|it|agents?|makers?|leads?|button|bug|crash)\\b"

    /// The owner wants to be asked, so the question comes.
    private static let askFirst = "\\b(?:ask|check with|tell|wait for|show) (?:me|my)\\b|\\b(?:my|your) (?:ok|okay|go|yes)\\b|\\b(?:approv\\w*|confirm\\w*|permission|wait|not yet|first)\\b"

    private static let refusal = "\\b(?:no|without|don'?t|do not|never|not|stop|avoid|instead of)\\b(?: \\S+){0,5} (?:\(workers)|group|ring|team)\\b"
    // rebrand:keep-end

    /// Without what the owner only quotes or pastes along: code, quoted lines, another's text.
    private static func ownWords(_ message: String) -> String {
        var text = message.replacingOccurrences(of: "’", with: "'").lowercased()
        for pattern in ["(?s)```.*?(?:```|$)", "(?s)<pasted_content.*?(?:</pasted_content[^>]*>|$)", "`[^`\n]*`", "\"[^\"\n]*\"", "“[^”\n]*”", "(?m)^\\s*>.*$",
                        // What follows "she wrote:", "Steps:" or a number is a text, an example or a list, not surely an order.
                        ":[ \\t]*\\n\\s*(?:\\S.*(?:\\n|$))+", "(?m):.*$", "(?m)^\\s*\\d{1,2}[.)] .*$"] {
            text = text.replacingOccurrences(of: pattern, with: " . ", options: .regularExpression)
        }
        return text
    }

    /// Questions ask about helpers, not for them, unless they are put as a request.
    private static func clauses(of text: String) -> [String] {
        var clauses: [String] = [], current = ""
        for character in text {
            guard ".!?;:\n".contains(character) else { current.append(character); continue }
            if character != "?" || matches("\\b(?:can|could|would|will) you\\b|\\bplease\\b", current) { clauses.append(current) }
            current = ""
        }
        clauses.append(current)
        return clauses.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.filter { !$0.isEmpty }
    }

    private static let numbers = ["a": 1, "an": 1, "one": 1, "two": 2, "a couple of": 2, "three": 3, "four": 4, "five": 5,
                                  "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10]

    /// The sum over kinds: "1 codex and 2 claudes" is 3. Nil when no number is named.
    private static func number(in clause: String) -> Int? {
        let pattern = "\\b(\\d{1,3}|a couple of|an?|one|two|three|four|five|six|seven|eight|nine|ten) (?:\\w+ ){0,2}?\(workers)\\b"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let found = regex.matches(in: clause, range: NSRange(clause.startIndex..., in: clause)).compactMap { match -> Int? in
            guard let range = Range(match.range(at: 1), in: clause) else { return nil }
            return Int(clause[range]) ?? numbers[String(clause[range])]
        }
        return found.isEmpty ? nil : found.reduce(0, +)
    }

    private static func isOrder(_ clause: String) -> Bool {
        guard let found = clause.range(of: request, options: .regularExpression) else { return false }
        return !matches(story, String(clause[..<found.lowerBound]))
    }

    private static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }
}
