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

    init(starts: [Start], items: [String: JellyfinItem], calendar: Calendar = YearRecapCalendar.utc) {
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
    let availableCount: Int?
    let watchedCount: Int?
    let reserveRequests: Bool
    let spotlight: YearRecapReport.Spotlight?

    init(_ report: YearRecapReport, highlights: YearRecapHighlights? = nil, requestCount: Int? = nil,
         availableCount: Int? = nil, watchedCount: Int? = nil, reserveRequests: Bool = false) {
        self.report = report
        self.highlights = highlights
        self.requestCount = requestCount
        self.availableCount = availableCount
        self.watchedCount = watchedCount
        self.reserveRequests = reserveRequests
        if let more = report.spotlight?.value, more.isValid(for: report) { spotlight = more }
        else { spotlight = nil }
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
        if let spotlight { return spotlight.days.filter { $0 != 0 }.count }
        if report.tracearr == nil { return report.activeDays }
        guard let days = highlights?.daysWithStarts, days > 0 else { return nil }
        return days
    }

    var posterTitles: [YearRecapReport.Title] {
        let leads = [spotlight?.firstMovie, movie, series, highlights?.series].compactMap { $0 }
        var seen = Set<String>()
        return (leads + (spotlight?.posters ?? [])).filter { seen.insert($0.id).inserted }
    }

    var artworkQueue: [YearRecapReport.Title] {
        Array(posterTitles.filter(\.hasPoster).prefix(8))
    }

    /// Keep editorial order after selecting the strongest facts. Unique slots for
    /// quizzes replace the corresponding numerical answer so there is no spoiler.
    var slides: [Slide] {
        guard report.empty == nil else { return [] }
        var entries: [(slide: Slide, score: Int)] = []
        func add(_ slide: Slide, _ score: Int) { entries.append((slide, score)) }
        let more = spotlight
        let rich = more != nil && report.recordedSessions >= 5
        if more?.firstMovie != nil { add(.firstMovie, 84) }
        add(rich && quiz(.quizTime) != nil ? .quizTime : .time, 120)
        if hasTitleCounts && (movies > 0 || episodes > 0) {
            add(rich && quiz(.quizMovies) != nil ? .quizMovies : .format, 119)
        }
        if !genres.isEmpty { add(.genres, genres.count == 1 ? 46 : 77) }
        if let person = more?.director, person.titles >= 2 { add(.director, 57 + min(10, person.titles) * 3) }
        if let movie, movie.count > 1 || movie.id != more?.firstMovie?.id {
            add(.rewatch, report.rewatch != nil ? 94 : (movie.count >= 2 ? 72 : 28))
        }
        if let person = more?.actor, person.titles >= 2 { add(.actor, 56 + min(15, person.titles) * 2) }
        if let more {
            if more.days.filter({ $0 != 0 }).count >= 3 { add(.calendar, 79) }
            if more.totalStarts >= 5 && more.nightStarts >= 2 {
                let fraction = Double(more.nightStarts) / Double(more.totalStarts)
                add(.night, 49 + Int(fraction * 45))
            }
            if more.streak >= 3 { add(.streak, 68 + min(22, more.streak)) }
        }
        if activePeak != nil || startPeak != nil || highlights?.peakWeekday != nil { add(.rhythm, 61) }
        if more != nil, let show = highlights?.series, show.count > 1 {
            add(.series, 61 + min(31, show.count))
        }
        if report.marathon != nil || (series != nil && more == nil) { add(.marathon, 93) }
        else if highlights?.busyDay != nil && (more != nil || series == nil) { add(.doubleBill, 52) }
        if let more, more.ratings > 0 || more.reviews > 0 { add(.critic, more.reviews > 0 ? 91 : 78) }
        if requestCount != nil || reserveRequests { add(.requests, 104) }
        if report.recordedSessions >= 3 && (movies > 0 || episodes > 0 || movie != nil || series != nil) { add(.persona, 110) }
        let best = entries.indices.sorted {
            let lhs = entries[$0].score, rhs = entries[$1].score
            return lhs == rhs ? $0 < $1 : lhs > rhs
        }.prefix(13).sorted()
        var selected = best.map { entries[$0].slide }
        // Keep a few ordinary cards between the two questions. The counts
        // are revealed in place so the progress indicator never shifts.
        if selected.count >= 6, selected.contains(.quizTime), let second = selected.firstIndex(of: .quizMovies) {
            selected.remove(at: second)
            selected.insert(.quizMovies, at: max(4, (selected.count + 1) / 2))
        }
        return [.cover] + selected + [.finale]
    }

    struct Quiz {
        let prompt: String
        let unit: String
        let answer: Int
        let options: [Int]
    }

    func quiz(_ slide: Slide) -> Quiz? {
        let ru = Locale.current.language.languageCode?.identifier == "ru"
        let prompt: String, unit: String, value: Int
        switch slide {
        case .quizTime:
            guard let durationMs, durationMs >= 3 * 3_600_000 else { return nil }
            prompt = ru ? "Примерно сколько часов вы провели у экрана?" : "About how many hours did you watch?"
            unit = ru ? "ч" : "h"
            value = Int((Double(durationMs) / 3_600_000).rounded(.toNearestOrEven))
        case .quizMovies:
            guard hasTitleCounts, max(movies, episodes) >= 3 else { return nil }
            if movies >= 3 {
                prompt = ru ? "Сколько разных фильмов вы включали?" : "How many different movies did you start?"
                value = movies
            } else {
                prompt = ru ? "Сколько разных серий вы включали?" : "How many different episodes did you start?"
                value = episodes
            }
            unit = ""
        default: return nil
        }
        guard value < Int.max / 2 else { return nil }
        let step = max(1, value / 5)
        let offset = (value % 3 + report.year + (slide == .quizTime ? 1 : 0)) % 3
        let choices = (0..<3).map { value + ($0 - offset) * step }
        return Quiz(prompt: prompt, unit: unit, answer: value, options: choices)
    }

    enum Persona { case encore, serial, explorer, cinephile, curator, debut }

    var persona: Persona {
        let sample = Double(max(1, movies + episodes))
        var ranks = [(Persona, Double)]()
        if let replay = report.rewatch {
            ranks.append((.encore, min(1.0, Double(replay.count) / 5) * 0.65 + 0.35 * min(1, Double(replay.count) / Double(max(1, movies)))))
        }
        if episodes > 0 || report.marathon != nil {
            ranks.append((.serial, Double(episodes) / sample * 0.72 + min(0.28, Double(report.marathon?.count ?? 0) / 25)))
        }
        if let count = requestCount, count >= 5 {
            ranks.append((.curator, 0.26 + min(0.62, Double(count) / max(30, sample))))
        }
        if genres.count >= 3, let first = genres.first, let last = genres.last {
            ranks.append((.explorer, 0.35 + 0.4 * Double(last.titles) / Double(max(1, first.titles))))
        }
        if movies > 1 || (highlights?.movie?.count ?? 0) > 1 { ranks.append((.cinephile, Double(movies) / sample * 0.7)) }
        return ranks.max { $0.1 < $1.1 }?.0 ?? .debut
    }
}
