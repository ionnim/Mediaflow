import Foundation

/// A date, not a particular button or localized title, identifies the calendar entry.
/// The finale and the last group of episodes therefore share a receipt.
struct CatalogReleaseEvent: Identifiable, Equatable {
    enum Kind: Equatable {
        case movie([TechFacts.MovieReleases.Release])
        case episodes(season: Int, numbers: [Int])
        case fullSeason(Int)
        case premiere(season: Int?)
    }

    let tmdbID: Int
    let day: ReleaseDay
    let kind: Kind

    var titleLink: SharedTitleLink? {
        switch kind {
        case .movie: SharedTitleLink(catalog: .movie, tmdbID: tmdbID)
        case .episodes, .fullSeason, .premiere: SharedTitleLink(catalog: .series, tmdbID: tmdbID)
        }
    }

    /// Apple's day-before alert for all-day events is at 09:00 on the previous local day.
    func reminderDate(in timeZone: TimeZone = .current) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let start = day.interval(in: timeZone)?.start,
              let previous = calendar.date(byAdding: .day, value: -1, to: start) else { return nil }
        return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: previous)
    }

    var id: String {
        let scope: String
        switch kind {
        case .movie: scope = "movie"
        case .episodes(let number, _), .fullSeason(let number): scope = "tv-\(number)"
        case .premiere(let number): scope = "tv-\(number ?? 1)"
        }
        return "\(day.isoDate)/\(scope)/\(tmdbID)"
    }

    var label: String {
        switch kind {
        case .movie(let formats):
            return formats.map { release in
                let name: String
                switch release.distribution {
                case .theatrical: name = String(localized: "catalog.calendar.theatrical")
                case .digital: name = String(localized: "catalog.calendar.digital")
                case .physical: name = String(localized: "catalog.calendar.physical")
                case nil: name = String(localized: "detail.tech.premiere")
                }
                return release.country.map { "\(name) (\($0))" } ?? name
            }.joined(separator: EpisodeMetadataFormatter.separator)
        case .episodes(let number, let episodes):
            return episodes.enumerated().map { index, episode in
                EpisodeMetadataFormatter.seasonEpisode(season: index == 0 ? number : nil, episode: episode)
            }.joined(separator: ", ")
        case .fullSeason(let number):
            return String(localized: "catalog.calendar.fullSeason \(number)")
        case .premiere(let number):
            if let number { return String(localized: "catalog.calendar.seasonPremiere \(number)") }
            return String(localized: "detail.tech.premiere")
        }
    }

    static func movies(tmdbID: Int, dates: [TechFacts.MovieReleases.Release]) -> [Self] {
        let groups = Dictionary(grouping: dates, by: \.day)
        return groups.map { Self(tmdbID: tmdbID, day: $0.key, kind: .movie($0.value)) }
            .sorted { $0.day < $1.day }
    }
}

struct CatalogSeasonSchedule {
    let episodes: [CatalogReleaseEvent]
    let hasDatedEpisodes: Bool
    let fullSeason: CatalogReleaseEvent?
    let isIncomplete: Bool

    init(tmdbID: Int, season: SeerrSeason, detail: SeerrSeasonDetail?, next: SeerrEpisode?,
         firstAirDay: ReleaseDay?, today: ReleaseDay) {
        let number = season.seasonNumber
        let detail = detail?.seasonNumber == number ? detail : nil
        let next = next?.seasonNumber == number ? next : nil
        let regular = detail?.regularEpisodes(for: number) ?? []
        var dates: [Int: ReleaseDay] = [:]
        var conflicts = Set<Int>()
        for episode in regular {
            guard let day = ReleaseDay(episode.airDate) else { continue }
            let n = episode.episodeNumber
            if let previous = dates[n], previous != day { conflicts.insert(n) }
            dates[n] = day
        }
        if let next, next.episodeNumber > 0,
           let day = ReleaseDay(next.airDate), dates[next.episodeNumber] == nil {
            dates[next.episodeNumber] = day
        }
        for n in conflicts { dates[n] = nil }

        let groups = Dictionary(grouping: dates.filter { $0.value >= today }, by: \.value)
        hasDatedEpisodes = !groups.isEmpty
        var events = groups.map { day, numbers in
            CatalogReleaseEvent(tmdbID: tmdbID, day: day, kind: .episodes(season: number, numbers: numbers.map(\.key).sorted()))
        }
        // A season start is useful on its own. It says nothing about when the other episodes air.
        if dates[1] == nil, !conflicts.contains(1),
           let premiere = ReleaseDay(detail?.airDate) ?? ReleaseDay(season.airDate) ?? (number == 1 ? firstAirDay : nil),
           premiere >= today, groups[premiere] == nil, dates.values.allSatisfy({ $0 > premiere }) {
            events.append(.init(tmdbID: tmdbID, day: premiere, kind: .premiere(season: number)))
        }
        episodes = events.sorted { $0.day < $1.day }

        // A truncated list (e.g. part one) must never be treated as a complete season.
        // Require an explicit count and a date for every regular episode, including past ones.
        let highest = max(regular.map(\.episodeNumber).max() ?? 0, next?.episodeNumber ?? 0)
        if let count = season.episodeCount, count > 0, highest == count, dates.count == count,
           let lastDay = dates.values.max() {
            fullSeason = lastDay < today ? nil : .init(tmdbID: tmdbID, day: lastDay, kind: .fullSeason(number))
            isIncomplete = false
        } else {
            fullSeason = nil
            isIncomplete = true
        }
    }

    /// Use the summary and already loaded episodes. Only the season chosen in the sheet
    /// should cause a network request.
    static func candidates(series: SeerrTVDetail, loaded: [Int: SeerrSeasonDetail],
                           firstAirDay: ReleaseDay?, today: ReleaseDay) -> [SeerrSeason] {
        var seasons = (series.seasons ?? []).filter { $0.seasonNumber > 0 }
        let next = series.nextEpisodeToAir
        if let n = next?.seasonNumber, n > 0, !seasons.contains(where: { $0.seasonNumber == n }) {
            seasons.append(SeerrSeason(id: n, seasonNumber: n, name: nil, overview: nil,
                                       episodeCount: nil, airDate: nil, posterPath: nil))
        }
        let latest = seasons.map(\.seasonNumber).max()
        var choices: [(SeerrSeason, ReleaseDay?)] = []
        for season in seasons {
            let number = season.seasonNumber
            let schedule = Self(tmdbID: series.id, season: season, detail: loaded[number], next: next,
                                firstAirDay: firstAirDay, today: today)
            let day = schedule.episodes.first?.day
            let unscheduled = ReleaseDay(season.airDate) == nil && (number != 1 || firstAirDay == nil)
            if day != nil || (schedule.isIncomplete && (unscheduled || next?.seasonNumber == number
                    || (series.inProduction == true && latest == number))) {
                choices.append((season, day))
            }
        }
        return choices.sorted { lhs, rhs in
            if let a = lhs.1, let b = rhs.1, a != b { return a < b }
            if (lhs.1 == nil) != (rhs.1 == nil) { return rhs.1 == nil }
            return lhs.0.seasonNumber < rhs.0.seasonNumber
        }.map(\.0)
    }
}

struct CatalogCalendarSource: Identifiable {
    let id: String
    private let events: [CatalogReleaseEvent]
    let seasons: [SeerrSeason]
    let next: SeerrEpisode?
    let firstAirDay: ReleaseDay?

    // Keep the original civil days so an open sheet can follow a time zone change in either direction.
    func events(onOrAfter today: ReleaseDay) -> [CatalogReleaseEvent] {
        events.filter { $0.day >= today }
    }

    init?(media: SeerrMedia, movie: TechFacts.MovieReleases, series: SeerrTVDetail?,
          loaded: [Int: SeerrSeasonDetail], today: ReleaseDay) {
        guard media.id > 0 else { return nil }
        id = media.stableKey
        if media.mediaType == .movie {
            let dates = movie.dates
            if !dates.isEmpty && dates.allSatisfy({ $0.day < today }) { return nil }
            events = CatalogReleaseEvent.movies(tmdbID: media.id, dates: dates)
            seasons = []
            next = nil
            firstAirDay = nil
        } else if let series {
            next = series.nextEpisodeToAir
            let first = ReleaseDay(series.firstAirDate) ?? ReleaseDay(media.firstAirDate)
            firstAirDay = first
            seasons = CatalogSeasonSchedule.candidates(series: series, loaded: loaded, firstAirDay: first, today: today)
            if seasons.isEmpty, let first, first >= today {
                events = [.init(tmdbID: media.id, day: first, kind: .premiere(season: nil))]
            } else {
                if seasons.isEmpty && (first != nil || series.inProduction == false) { return nil }
                events = []
            }
        } else {
            return nil
        }
    }
}
