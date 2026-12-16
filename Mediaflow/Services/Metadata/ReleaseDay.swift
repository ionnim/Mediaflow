import Foundation

/// TMDB's release and air dates are civil days, even when encoded as midnight UTC.
/// Keep comparisons independent of the device zone until creating an all-day event.
nonisolated struct ReleaseDay: Hashable, Comparable, Sendable {
    private static let format = Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day()
    private let utcDay: Date

    init?(_ raw: String?) {
        guard let raw, raw.count == 10 || (raw.dropFirst(10).first == "T" && ISODateParser.parse(raw) != nil)
        else { return nil }
        let day = String(raw.prefix(10))
        guard let value = try? Self.format.parse(day), Self.format.format(value) == day else { return nil }
        utcDay = value
    }

    init(now: Date = .now, timeZone: TimeZone = .current) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        utcDay = calendar.startOfDay(for: now.addingTimeInterval(TimeInterval(timeZone.secondsFromGMT(for: now))))
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.utcDay < rhs.utcDay }

    var isoDate: String { Self.format.format(utcDay) }

    var formatted: String {
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
        style.timeZone = .gmt
        return utcDay.formatted(style)
    }

    func interval(in timeZone: TimeZone) -> DateInterval? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let components = calendar.dateComponents([.year, .month, .day], from: utcDay)
        calendar.timeZone = timeZone
        guard let local = calendar.date(from: components),
              ReleaseDay(now: local, timeZone: timeZone) == self else { return nil }
        return calendar.dateInterval(of: .day, for: local)
    }
}
