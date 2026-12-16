import Foundation

/// Only completed, profile-scoped history queries feed these rankings. Starts
/// never imply a completion, a rewatch or a continuous marathon.
struct YearRecapHighlights: Equatable {
    struct Start {
        let itemID: String
        let date: Date
    }

    struct BusyDay: Equatable {
        let date: Date
        let titles: Int
    }

    let movies: Int
    let episodes: Int
    let months: [Int]
    let daysWithStarts: Int
    var starts: Int { weekdays.reduce(0, +) }
    let genres: [YearRecapReport.Genre]
    let movie: YearRecapReport.Title?
    let series: YearRecapReport.Title?
    let weekdays: [Int]
    let busyDay: BusyDay?

    init?(report: YearRecapReport) {
        guard let details = report.highlights?.value, details.isValid(for: report) else { return nil }
        movies = details.movies
        episodes = details.episodes
        months = details.months
        weekdays = details.weekdays
        daysWithStarts = details.daysWithStarts
        movie = details.movie
        series = details.series
        genres = Self.topGenres(details.genreGroups)
        busyDay = details.busyDay.map {
            BusyDay(date: YearRecapCalendar.date($0.dateUtcMs), titles: $0.titles)
        }
    }

    init(starts: [Start], items: [String: JellyfinItem]) {
        let calendar = YearRecapCalendar.utc
        var days = Array(repeating: 0, count: 7)
        var monthCounts = Array(repeating: 0, count: 12)
        var byDate: [Date: Set<String>] = [:]
        var movieStarts: [String: Int] = [:]
        var episodes: [String: Set<String>] = [:]
        for start in starts {
            guard let item = items[start.itemID] else { continue }
            let subject: String
            if item.type == .movie {
                subject = start.itemID
                movieStarts[subject, default: 0] += 1
            } else if item.type == .episode, let parent = item.seriesId.flatMap(JellyfinStatisticsService.posterItemKey),
                      items[parent]?.type == .series {
                subject = parent
                episodes[parent, default: []].insert(start.itemID)
            } else {
                continue
            }
            // Monday first. Only include visible films and episodes of accessible series.
            days[(calendar.component(.weekday, from: start.date) + 5) % 7] += 1
            monthCounts[calendar.component(.month, from: start.date) - 1] += 1
            byDate[calendar.startOfDay(for: start.date), default: []].insert(subject)
        }
        // A whole season has one set of genres, regardless of how often its episodes started.
        genres = Self.topGenres(Set(movieStarts.keys).union(episodes.keys).map { subject in
            .init(names: items[subject]?.genres ?? [], titles: 1)
        })
        movies = movieStarts.count
        self.episodes = episodes.values.reduce(0) { $0 + $1.count }
        daysWithStarts = byDate.count
        months = monthCounts
        weekdays = days
        busyDay = byDate.map { BusyDay(date: $0.key, titles: $0.value.count) }
            .filter { $0.titles >= 2 }
            .sorted { ($0.titles, $0.date) > ($1.titles, $1.date) }.first
        func feature(_ counts: [String: Int]) -> YearRecapReport.Title? {
            let ranked = counts.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            for (id, count) in ranked {
                guard let item = items[id], !item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                return .init(itemId: id, name: item.name, count: count, hasPoster: item.imageTags?.primary != nil)
            }
            return nil
        }
        movie = feature(movieStarts)
        series = feature(episodes.mapValues(\.count))
    }

    /// Translate and deduplicate within a title's genre set before weighting it. One
    /// movie tagged both "Science Fiction" and "Фантастика" still counts once.
    private static func topGenres(_ groups: [YearRecapReport.Highlights.GenreGroup]) -> [YearRecapReport.Genre] {
        var counts: [String: Int] = [:]
        var names: [String: String] = [:]
        for group in groups {
            for name in GenreFilter.displayNames(group.names, russian: true) {
                let key = name.lowercased()
                names[key] = name
                counts[key, default: 0] += group.titles
            }
        }
        var ranked = counts.map { YearRecapReport.Genre(name: names[$0.key] ?? $0.key, titles: $0.value) }
        ranked.sort { $0.titles == $1.titles ? $0.name < $1.name : $0.titles > $1.titles }
        return Array(ranked.prefix(3))
    }

    var peakMonth: Int? {
        guard months.filter({ $0 > 0 }).count > 1, let peak = months.max(),
              let index = months.firstIndex(of: peak) else { return nil }
        return index + 1
    }

    var peakWeekday: Int? {
        guard let peak = weekdays.max(), peak > 1 else { return nil }
        return weekdays.firstIndex(of: peak)
    }
}

/// Compose the same slides from the server aggregate or the older history-based rankings.
struct YearRecapStory {
    typealias Slide = YearRecapReport.Slide
    let report: YearRecapReport
    let highlights: YearRecapHighlights?
    let requestCount: Int?

    init(_ report: YearRecapReport, highlights: YearRecapHighlights? = nil, requestCount: Int? = nil) {
        self.report = report
        self.highlights = highlights
        self.requestCount = requestCount
    }

    var genres: [YearRecapReport.Genre] {
        if report.tracearr != nil || report.genres.isEmpty { return highlights?.genres ?? [] }
        var seen = Set<String>()
        return report.genres.compactMap { genre in
            let name = GenreFilter.displayName(genre.name, russian: true)
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { return nil }
            return YearRecapReport.Genre(name: name, titles: genre.titles)
        }
    }

    var movie: YearRecapReport.Title? { report.rewatch ?? highlights?.movie }
    var series: YearRecapReport.Title? { report.marathon ?? highlights?.series }
    var movies: Int {
        guard let archive = report.tracearr else { return report.facts.movies }
        if report.facts.movies == 0 { return archive.movies }
        if archive.movies == 0 { return report.facts.movies }
        return highlights?.movies ?? 0
    }
    var episodes: Int {
        guard let archive = report.tracearr else { return report.facts.episodes }
        if report.facts.episodes == 0 { return archive.episodes }
        if archive.episodes == 0 { return report.facts.episodes }
        return highlights?.episodes ?? 0
    }
    var hasTitleCounts: Bool {
        guard let archive = report.tracearr else { return true }
        return highlights != nil || ((report.facts.movies == 0 || archive.movies == 0)
            && (report.facts.episodes == 0 || archive.episodes == 0))
    }

    // Recorded durations are estimates. Keep the actual active intervals and the
    // plugin's completion rules intact, even when the story includes older starts.
    var durationMs: Int64? {
        StatisticsFormatting.combine(report.activeMs > 0 ? report.activeMs : nil, report.tracearr?.reportedWatchMs)
    }
    var estimatedTime: Bool { (report.tracearr?.reportedWatchMs ?? 0) > 0 }
    var activePeak: YearRecapReport.Month? { report.tracearr == nil ? report.peakMonth : nil }
    var startPeak: Int? { highlights?.peakMonth }
    var activeDays: Int? {
        if report.tracearr == nil { return report.activeDays }
        guard let days = highlights?.daysWithStarts, days > 0 else { return nil }
        return days
    }

    var slides: [Slide] {
        guard report.empty == nil else { return [] }
        var slides: [Slide] = [.cover, .time]
        if hasTitleCounts && (movies > 0 || episodes > 0) { slides.append(.format) }
        if !genres.isEmpty { slides.append(.genres) }
        if movie != nil { slides.append(.rewatch) }
        if activePeak != nil || startPeak != nil || highlights?.peakWeekday != nil { slides.append(.rhythm) }
        if series != nil { slides.append(.marathon) }
        else if highlights?.busyDay != nil { slides.append(.doubleBill) }
        if requestCount != nil { slides.append(.requests) }
        if report.recordedSessions >= 3 && (movies > 0 || episodes > 0 || movie != nil || series != nil) {
            slides.append(.persona)
        }
        slides.append(.finale)
        return slides
    }

    enum Persona { case encore, serial, explorer, cinephile, curator, debut }

    var persona: Persona {
        if report.rewatch != nil { return .encore }
        if report.marathon != nil || episodes > movies { return .serial }
        if let requestCount, requestCount >= 5 { return .curator }
        if genres.count >= 3 { return .explorer }
        if movies > 1 || (highlights?.movie?.count ?? 0) > 1 { return .cinephile }
        return .debut
    }
}
