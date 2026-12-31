import Foundation

/// A time of day in a time zone, as the scheduler on the server keeps it: 9:00 stays 9:00 when the clocks change.
struct ScheduleClock: Codable, Equatable, Hashable, Sendable {
    static let week = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]

    /// "09:00".
    var at: String
    var days: [String]
    var zone: String

    init(hour: Int, minute: Int, days: [String] = ScheduleClock.week, zone: String = ScheduleClock.zoneHere) {
        at = String(format: "%02d:%02d", hour, minute)
        self.days = Self.week.filter(days.contains)
        self.zone = zone
    }

    var hour: Int { Int(at.prefix(2)) ?? 0 }
    var minute: Int { Int(at.suffix(2)) ?? 0 }

    static var zoneHere: String { known(TimeZone.current.identifier) }

    /// A Mac may use the old name of a zone. The server has only the present ones and refuses the others.
    static func known(_ zone: String) -> String {
        ["Asia/Calcutta": "Asia/Kolkata", "Asia/Katmandu": "Asia/Kathmandu", "Asia/Rangoon": "Asia/Yangon", "Asia/Saigon": "Asia/Ho_Chi_Minh",
         "Europe/Kiev": "Europe/Kyiv", "America/Buenos_Aires": "America/Argentina/Buenos_Aires", "America/Godthab": "America/Nuuk",
         "America/Indianapolis": "America/Indiana/Indianapolis", "America/Louisville": "America/Kentucky/Louisville",
         "Atlantic/Faeroe": "Atlantic/Faroe", "Pacific/Truk": "Pacific/Chuuk", "Pacific/Ponape": "Pacific/Pohnpei",
         "US/Eastern": "America/New_York", "US/Central": "America/Chicago", "US/Mountain": "America/Denver", "US/Pacific": "America/Los_Angeles"][zone] ?? zone
    }
}

/// When a task runs: at a time of day, or again and again after so many minutes.
enum ScheduleWhen: Equatable, Hashable, Sendable {
    case clock(ScheduleClock)
    case every(minutes: Int)

    /// The action's own field.
    var json: BrainJSON {
        switch self {
        case .every(let minutes): return .object(["every_minutes": .int(minutes)])
        case .clock(let clock):
            return .object(["at": .string(clock.at), "days": .array(clock.days.map(BrainJSON.string)), "zone": .string(clock.zone)])
        }
    }

    /// "Every day at 9:00". The zone shows only when it isn't this Mac's.
    func text(locale: Locale = .current, zoneHere: String = ScheduleClock.zoneHere) -> String {
        switch self {
        case .every(let minutes): return Self.interval(minutes)
        case .clock(let clock):
            return "\(Self.days(clock.days)) at \(Self.time(clock, locale: locale))" + (clock.zone == zoneHere ? "" : " (\(clock.zone))")
        }
    }

    /// Words that `ScheduleWords` reads back as the same time, for a field the owner can change.
    var words: String {
        switch self {
        case .every(let minutes): return Self.interval(minutes).lowercased()
        case .clock(let clock):
            let days = clock.days.count == 7 ? "every day" : "every " + clock.days.compactMap { Self.names[$0] }.joined(separator: ", ")
            return "\(days) at \(clock.at)"
        }
    }

    private static let names = ["mon": "Monday", "tue": "Tuesday", "wed": "Wednesday", "thu": "Thursday", "fri": "Friday", "sat": "Saturday", "sun": "Sunday"]

    static func interval(_ minutes: Int) -> String {
        for (size, unit) in [(10_080, "week"), (1_440, "day"), (60, "hour"), (1, "minute")] where minutes % size == 0 {
            let count = minutes / size
            return count == 1 ? "Every \(unit)" : "Every \(count) \(unit)s"
        }
        return "Every \(minutes) minutes"
    }

    static func days(_ days: [String]) -> String {
        if days.count == 7 { return "Every day" }
        if days == Array(ScheduleClock.week.prefix(5)) { return "Monday to Friday" }
        if days == ["sat", "sun"] { return "Saturday and Sunday" }
        if days.count == 1, let name = days.first.flatMap({ names[$0] }) { return "Every \(name)" }
        return days.map(\.capitalized).joined(separator: ", ")
    }

    /// As this Mac writes times: 21:00 or 9:00 PM.
    static func time(_ clock: ScheduleClock, locale: Locale) -> String {
        var parts = DateComponents()
        (parts.year, parts.month, parts.day, parts.hour, parts.minute) = (2001, 1, 1, clock.hour, clock.minute)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        guard let date = calendar.date(from: parts) else { return clock.at }
        let format = DateFormatter()
        (format.locale, format.timeZone, format.dateStyle, format.timeStyle) = (locale, calendar.timeZone, .none, .short)
        return format.string(from: date)
    }
}
