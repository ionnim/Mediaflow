#if !os(tvOS)
import Foundation

/// A release is a calendar day, never a UTC timestamp. Preserve that day across travel and DST.
/// ISO components are Gregorian. Week boundaries and labels follow the device's calendar.
nonisolated struct ShelfCalendar {
    var calendar: Calendar = .current

    func date(_ day: String) -> Date? {
        guard day.utf8.count == 10, day.split(separator: "-").map(\.count) == [4, 2, 2] else { return nil }
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return date(parts[0] * 10000 + parts[1] * 100 + parts[2])
    }

    private var civil: Calendar {
        var civil = Calendar(identifier: .gregorian)
        civil.timeZone = calendar.timeZone
        return civil
    }

    func key(_ date: Date) -> Int {
        let parts = civil.dateComponents([.year, .month, .day], from: date)
        return (parts.year ?? 0) * 10000 + (parts.month ?? 0) * 100 + (parts.day ?? 0)
    }

    func date(_ key: Int) -> Date? {
        guard (10000101...99991231).contains(key),
              let value = civil.date(from: DateComponents(year: key / 10000, month: key / 100 % 100, day: key % 100, hour: 12)),
              self.key(value) == key else { return nil }
        return value
    }

    func offset(_ day: Date, by delta: Int) -> Date {
        calendar.date(byAdding: .day, value: delta, to: day) ?? day
    }

    func week(of day: Date) -> [Date] {
        let index = (calendar.component(.weekday, from: day) - calendar.firstWeekday + 7) % 7
        return (0..<7).map { offset(day, by: $0 - index) }
    }

    struct Selection {
        let day: Date
        let previous: Int?
        let next: Int?
        let previousWeek: Int?
        let nextWeek: Int?
    }

    /// Navigate releases, including when a previously selected day has disappeared.
    /// A week jump lands on the closest release outside the displayed calendar week.
    func selection(releases: [Date], cursor: Int, now: Date) -> Selection? {
        let today = calendar.startOfDay(for: now)
        let dates = Set(releases.filter { $0 >= today }.map(key)).sorted()
        guard let first = dates.first else { return nil }
        let selected = dates.first { $0 >= cursor } ?? first
        guard let day = date(selected) else { return nil }
        let week = week(of: day)
        let start = key(week[0]), end = key(week[6])
        return Selection(day: day, previous: dates.last { $0 < selected }, next: dates.first { $0 > selected },
                         previousWeek: dates.last { $0 < start }, nextWeek: dates.first { $0 > end })
    }
}
#endif
