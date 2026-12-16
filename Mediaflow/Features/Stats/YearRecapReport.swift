import Foundation

nonisolated enum YearRecapCalendar {
    static let firstSupportedYear = 1970

    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    static func year(at date: Date) -> Int { utc.component(.year, from: date) }

    static func ms(year: Int, month: Int = 1) -> Int64 {
        let calendar = utc
        let january = calendar.date(from: DateComponents(year: year, month: 1, day: 1))!
        let date = calendar.date(byAdding: .month, value: month - 1, to: january)!
        return Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
}

nonisolated struct YearRecapReport: Decodable, Equatable, Sendable {
    struct Coverage: Decodable, Equatable, Sendable {
        let coveredFromUtcMs: Int64?
        let coveredUntilUtcMs: Int64?
    }

    struct Facts: Decodable, Equatable, Sendable {
        let observedViews: Int
        let sessions: Int
        let confirmedViews: Int
        let completedViews: Int
        let movies: Int
        let episodes: Int

        var isValid: Bool {
            episodes >= 0 && movies >= 0 && completedViews >= 0 && completedViews <= confirmedViews
                && confirmedViews <= observedViews && observedViews <= sessions
                && movies <= confirmedViews && episodes <= confirmedViews - movies
        }
    }

    struct Month: Decodable, Equatable, Identifiable, Sendable {
        var id: Int { month }
        let month: Int
        let activeMs: Int64
        let activeDays: Int
        let unknownMs: Int64
        let coveredMs: Int64
    }

    struct Genre: Decodable, Equatable, Identifiable, Sendable {
        var id: String { name }
        let name: String
        let titles: Int
    }

    struct Title: Decodable, Equatable, Identifiable, Sendable {
        var id: String { itemId }
        let itemId: String
        let name: String
        let count: Int
        let hasPoster: Bool
    }

    struct TracearrHistory: Decodable, Equatable, Sendable {
        let sessions: Int
        let sessionsWithDuration: Int
        let reportedWatchMs: Int64?
        let movies: Int
        let episodes: Int

        var isValid: Bool {
            guard sessions > 0, (0...sessions).contains(sessionsWithDuration), movies >= 0,
                  movies <= sessions, (0...(sessions - movies)).contains(episodes) else { return false }
            if let reportedWatchMs { return sessionsWithDuration > 0 && reportedWatchMs >= 0 }
            return sessionsWithDuration == 0
        }
    }

    // Keep an unreadable optional extension from invalidating the base annual report.
    struct HighlightsResponse: Decodable, Equatable, Sendable {
        let value: Highlights?

        init(from decoder: any Decoder) {
            value = try? Highlights(from: decoder)
        }
    }

    struct Highlights: Decodable, Equatable, Sendable {
        struct GenreGroup: Decodable, Equatable, Sendable {
            let names: [String]
            let titles: Int
        }

        struct BusyDay: Decodable, Equatable, Sendable {
            let dateUtcMs: Int64
            let titles: Int
        }

        let version: Int
        let archiveSessions: Int
        let nativeStarts: Int
        let movies: Int
        let episodes: Int
        let months: [Int]
        let weekdays: [Int]
        let daysWithStarts: Int
        let busyDay: BusyDay?
        let movie: Title?
        let series: Title?
        let genreGroups: [GenreGroup]

        func isValid(for report: YearRecapReport) -> Bool {
            let dayMs: Int64 = 86_400_000
            let elapsedDays = Int((report.untilUtcMs - report.fromUtcMs + dayMs - 1) / dayMs)
            // Some archived items have no accessible parent. Native starts use the history
            // rules, so the annual collector's confirmed-view count is not their upper bound.
            guard version == 1, archiveSessions == (report.tracearr?.sessions ?? 0),
                  months.count == 12, weekdays.count == 7,
                  months.dropFirst(report.months.count).allSatisfy({ $0 == 0 }),
                  let starts = Self.total(months), Self.total(weekdays) == starts,
                  nativeStarts >= 0, nativeStarts <= starts, starts - nativeStarts <= archiveSessions,
                  movies >= 0, movies <= starts, episodes >= 0, episodes <= starts - movies,
                  (movies + episodes > 0) == (starts > 0),
                  daysWithStarts >= max(months.filter { $0 > 0 }.count, weekdays.filter { $0 > 0 }.count),
                  daysWithStarts <= min(elapsedDays, starts),
                  YearRecapReport.validTitle(movie, minimum: 1, maximum: movies == 0 ? 0 : starts - episodes),
                  YearRecapReport.validTitle(series, minimum: 1, maximum: episodes) else { return false }
            if let busyDay {
                guard busyDay.titles >= 2, busyDay.titles <= movies + episodes,
                      busyDay.dateUtcMs.isMultiple(of: dayMs),
                      busyDay.dateUtcMs >= report.fromUtcMs, busyDay.dateUtcMs < report.untilUtcMs else { return false }
            }
            var remaining = movies + episodes
            for group in genreGroups {
                guard group.titles > 0, group.titles <= remaining else { return false }
                remaining -= group.titles
            }
            return true
        }

        private static func total(_ values: [Int]) -> Int? {
            var sum = 0
            for value in values {
                guard value >= 0, value <= Int.max - sum else { return nil }
                sum += value
            }
            return sum
        }
    }

    enum Slide: String, Equatable, Sendable {
        case cover, time, format, genres, rewatch, rhythm, marathon, doubleBill, requests, persona, finale
    }

    enum Empty: Equatable, Sendable {
        case noHistory, partialHistory, noConfirmedViews, zero
    }

    let serverId: String
    let year: Int
    let timeZone: String
    let rulesVersion: Int
    let fromUtcMs: Int64
    let untilUtcMs: Int64
    let coverage: Coverage
    let facts: Facts
    let months: [Month]
    let genres: [Genre]
    let rewatch: Title?
    let marathon: Title?
    let tracearr: TracearrHistory?
    let highlights: HighlightsResponse?

    var activeMs: Int64 { months.reduce(0) { $0 + $1.activeMs } }
    var recordedSessions: Int { facts.sessions + (tracearr?.sessions ?? 0) }
    var activeDays: Int { months.reduce(0) { $0 + $1.activeDays } }
    var coveredMs: Int64 { months.reduce(0) { $0 + $1.coveredMs } }
    var hasPlaybackGaps: Bool { months.reduce(0) { $0 + $1.unknownMs } >= Self.materialPlaybackGapMs }
    var isInProgress: Bool { untilUtcMs < YearRecapCalendar.ms(year: year + 1) }

    // The collector checks in every 15 seconds. Only the trailing checkpoint gets the
    // existing 45-second tolerance. A lost opening or an interior gap remains uncovered.
    var hasCompleteCollection: Bool {
        guard let start = coverage.coveredFromUtcMs, let end = coverage.coveredUntilUtcMs else { return false }
        return start == fromUtcMs && coveredMs == end - start
            && untilUtcMs - end <= (isInProgress ? 45_000 : 0)
    }

    var comparableMonths: [Month] {
        months.filter { month in
            let start = YearRecapCalendar.ms(year: year, month: month.month)
            let end = YearRecapCalendar.ms(year: year, month: month.month + 1)
            return end <= untilUtcMs && month.coveredMs * 100 >= (end - start) * 95
                && month.unknownMs < Self.materialPlaybackGapMs
        }
    }

    var peakMonth: Month? {
        let candidates = comparableMonths
        guard candidates.count >= 2 else { return nil }
        return candidates.sorted { ($0.activeMs, -$0.month) > ($1.activeMs, -$1.month) }.first.flatMap {
            $0.activeMs > 0 ? $0 : nil
        }
    }

    var empty: Empty? {
        guard facts.confirmedViews == 0, tracearr == nil else { return nil }
        if facts.sessions > 0 || months.contains(where: { $0.unknownMs > 0 }) { return .noConfirmedViews }
        if coveredMs == 0 { return .noHistory }
        return hasCompleteCollection ? .zero : .partialHistory
    }

    private static let materialPlaybackGapMs: Int64 = 30 * 60 * 1000

    func isValid(for requestedYear: Int) -> Bool {
        guard (YearRecapCalendar.firstSupportedYear...9998).contains(year), year == requestedYear, timeZone == "UTC", rulesVersion == 1,
              fromUtcMs == YearRecapCalendar.ms(year: year), untilUtcMs > fromUtcMs,
              untilUtcMs <= YearRecapCalendar.ms(year: year + 1), facts.isValid else { return false }
        let lastMonth = YearRecapCalendar.utc.component(.month, from: YearRecapCalendar.date(untilUtcMs - 1))
        guard months.map(\.month) == Array(1...lastMonth),
              months.allSatisfy({ month in
                  let start = YearRecapCalendar.ms(year: year, month: month.month)
                  let end = min(untilUtcMs, YearRecapCalendar.ms(year: year, month: month.month + 1))
                  let elapsed = end - start
                  let maxDays = Int((elapsed + 86_399_999) / 86_400_000)
                  return (0...elapsed).contains(month.activeMs) && (0...elapsed).contains(month.unknownMs)
                      && (0...elapsed).contains(month.coveredMs) && (0...maxDays).contains(month.activeDays)
                      && (month.activeMs > 0) == (month.activeDays > 0)
              }), (activeMs > 0) == (facts.confirmedViews > 0),
              genres.count <= 3, Set(genres.map(\.id)).count == genres.count,
              genres.allSatisfy({ !$0.name.isEmpty && $0.titles > 0 && $0.titles <= facts.movies + facts.episodes }),
              Self.validTitle(rewatch, minimum: 2, maximum: facts.completedViews),
              Self.validTitle(marathon, minimum: 3, maximum: facts.episodes),
              tracearr?.isValid != false,
              facts.sessions <= Int.max - (tracearr?.sessions ?? 0) else { return false }
        if let begin = coverage.coveredFromUtcMs, let end = coverage.coveredUntilUtcMs {
            return begin >= fromUtcMs && end <= untilUtcMs && begin < end && coveredMs > 0 && coveredMs <= end - begin
        }
        return coverage.coveredFromUtcMs == nil && coverage.coveredUntilUtcMs == nil && coveredMs == 0
    }

    private static func validTitle(_ title: Title?, minimum: Int, maximum: Int) -> Bool {
        guard let title else { return true }
        let id = title.itemId.utf8
        guard id.count == 32, id.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              !title.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return title.count >= minimum && title.count <= maximum
    }
}
