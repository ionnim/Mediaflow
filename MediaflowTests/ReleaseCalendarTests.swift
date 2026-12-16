import Foundation
import Testing
#if os(iOS)
import EventKit
#endif
@testable import Mediaflow

@MainActor
struct ReleaseCalendarTests {
    private let today = ReleaseDay("2027-03-14")!

    private func episode(_ n: Int, _ date: String?, season: Int = 2) -> SeerrEpisode {
        .init(id: n + 10, episodeNumber: n, seasonNumber: season, name: "Spoiler", overview: nil,
              stillPath: nil, airDate: date, voteAverage: nil, runtime: nil)
    }

    private func schedule(_ episodes: [SeerrEpisode], count: Int? = 3, start: String? = nil,
                          next: SeerrEpisode? = nil) -> CatalogSeasonSchedule {
        let season = SeerrSeason(id: 20, seasonNumber: 2, name: nil, overview: nil,
                                 episodeCount: count, airDate: start, posterPath: nil)
        let detail = SeerrSeasonDetail(id: 20, seasonNumber: 2, name: nil, overview: nil,
                                       airDate: nil, episodes: episodes)
        return .init(tmdbID: 10, season: season, detail: detail, next: next, firstAirDay: nil, today: today)
    }

    @Test func civilDaySurvivesUTCMidnightLocalMidnightAndZoneChanges() throws {
        let west = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let east = try #require(TimeZone(identifier: "Pacific/Kiritimati"))
        let instant = try #require(ISODateParser.parse("2027-03-14T07:59:59Z"))
        #expect(ReleaseDay(now: instant, timeZone: west).isoDate == "2027-03-13")
        #expect(ReleaseDay(now: instant.addingTimeInterval(1), timeZone: west) == today)
        #expect(ReleaseDay(now: instant, timeZone: east) == today)
        #expect(ReleaseDay("2027-03-14T00:00:00.000Z") == today)
        #expect(ReleaseDay("2027-03-14T00:00:00+09:00") == today)
        #expect(ReleaseDay("2027-02-29") == nil)
        #expect(ReleaseDay("2027-02-30T00:00:00Z") == nil)
        #expect(ReleaseDay("2027-03") == nil)
        #expect(ReleaseDay("2027-03-14garbage") == nil)
        for zone in [west, east] {
            let interval = try #require(today.interval(in: zone))
            #expect(ReleaseDay(now: interval.start, timeZone: zone) == today)
            #expect(ReleaseDay(now: interval.end, timeZone: zone).isoDate == "2027-03-15")
        }
        let spring = try #require(today.interval(in: west))
        let autumn = try #require(ReleaseDay("2027-11-07")?.interval(in: west))
        #expect(spring.duration == 82_800.0)
        #expect(autumn.duration == 90_000.0)
    }

    @Test func movieUsesCatalogRegionsCombinesFormatsAndExpiresAfterToday() throws {
        let releases = SeerrReleases(results: [
            .init(iso31661: "FR", releaseDates: [
                .init(certification: nil, releaseDate: "2027-03-13", type: 3),
                .init(certification: nil, releaseDate: "2027-02-30", type: 4),
                .init(certification: nil, releaseDate: "2027-03-14", type: 5)
            ]),
            .init(iso31661: "US", releaseDates: [
                .init(certification: nil, releaseDate: "2027-03-17", type: 3),
                .init(certification: nil, releaseDate: "2027-03-14T00:00:00.000Z", type: 4)
            ])
        ])
        let french = TechFacts.MovieReleases(releases: releases, region: "FR", fallbackPremiere: today)
        let movie = SeerrMedia.stub(tmdbID: 10, mediaType: .movie)
        let source = try #require(CatalogCalendarSource(media: movie, movie: french, series: nil, loaded: [:], today: today))
        let current = source.events(onOrAfter: today)
        #expect(current.count == 1)
        #expect(current.first?.day == today)
        guard case .movie(let formats) = current.first?.kind else { Issue.record("Missing event"); return }
        #expect(formats.map(\.distribution) == [.digital, .physical])
        #expect(formats.map(\.fallbackRegion) == ["US", nil])
        let us = TechFacts.MovieReleases(releases: releases, region: "US", fallbackPremiere: today)
        let events = CatalogReleaseEvent.movies(tmdbID: 10, dates: us.dates)
        #expect(events.map(\.day.isoDate) == ["2027-03-14", "2027-03-17"])
        #expect(events.first?.id == current.first?.id)
        let tomorrow = try #require(ReleaseDay("2027-03-15"))
        let yesterday = try #require(ReleaseDay("2027-03-13"))
        #expect(source.events(onOrAfter: tomorrow).isEmpty)
        #expect(source.events(onOrAfter: yesterday).count == 2)
        #expect(CatalogCalendarSource(media: movie, movie: french, series: nil, loaded: [:], today: tomorrow) == nil)
    }

    @Test func premiereAndUnknownDatesNeverInventAFormatOrDay() throws {
        let movie = SeerrMedia.stub(tmdbID: 10, mediaType: .movie)
        let generic = TechFacts.MovieReleases(releases: nil, region: "US", fallbackPremiere: today)
        #expect(generic.dates.count == 1)
        #expect(generic.dates.first?.distribution == nil)
        let missing = TechFacts.MovieReleases(releases: nil, region: "US", fallbackPremiere: nil)
        let source = try #require(CatalogCalendarSource(media: movie, movie: missing, series: nil, loaded: [:], today: today))
        #expect(source.events(onOrAfter: today).isEmpty)
    }

    @Test func weeklySeasonIncludesTodayAndIgnoresSpecialsAndTitles() {
        let plan = schedule([
            episode(1, "2027-03-07"), episode(2, "2027-03-14T00:00:00Z"),
            episode(3, "2027-03-21"), episode(0, "2027-04-04"), episode(4, "2027-04-11", season: 0)
        ])
        #expect(plan.episodes.map(\.day.isoDate) == ["2027-03-14", "2027-03-21"])
        #expect(plan.episodes.first?.label == "S2, E2")
        #expect(plan.fullSeason?.day.isoDate == "2027-03-21")
        #expect(plan.fullSeason?.id == plan.episodes.last?.id)
    }

    @Test func splitBatchSeasonUsesLatestActualDay() {
        let plan = schedule([episode(1, "2027-03-15"), episode(2, "2027-03-15"),
                             episode(3, "2027-08-20"), episode(4, "2027-08-19")], count: 4)
        #expect(plan.episodes.map(\.day.isoDate) == ["2027-03-15", "2027-08-19", "2027-08-20"])
        #expect(plan.episodes.first?.kind == .episodes(season: 2, numbers: [1, 2]))
        #expect(plan.fullSeason?.day.isoDate == "2027-08-20")
    }

    @Test func simultaneousEpisodesAndRepeatedMetadataMakeOneEntry() {
        let plan = schedule([episode(3, "2027-04-01"), episode(1, "2027-04-01"),
                             episode(2, "2027-04-01"), episode(2, "2027-04-01")])
        #expect(plan.episodes.count == 1)
        #expect(plan.episodes.first?.kind == .episodes(season: 2, numbers: [1, 2, 3]))
        #expect(plan.fullSeason?.id == plan.episodes.first?.id)
    }

    @Test func neverExtrapolatesMissingConflictingOrUnnumberedEpisodes() {
        for plan in [
            schedule([episode(1, "2027-03-15"), episode(2, "2027-03-22")]),
            schedule([episode(1, "2027-03-15"), episode(2, nil), episode(3, "2027-04-01")]),
            schedule([episode(1, "2027-03-15")], count: nil),
            schedule([episode(1, "2027-03-15"), episode(1, "2027-03-22")], count: 1),
            schedule([episode(1, "2027-03-15"), episode(2, nil)], count: 1),
            schedule([episode(1, "2027-03-15")], count: 1, next: episode(2, nil)),
            schedule([], start: "2027-03-15")
        ] {
            #expect(plan.fullSeason == nil)
            #expect(plan.isIncomplete)
        }
        #expect(schedule([], start: "2027-03-15").episodes.first?.kind == .premiere(season: 2))
        #expect(!schedule([], start: "2027-03-15").hasDatedEpisodes)
        #expect(schedule([], next: episode(3, "2027-04-01")).episodes.first?.kind == .episodes(season: 2, numbers: [3]))
        #expect(schedule([], next: episode(1, "2027-04-01", season: 0)).episodes.isEmpty)
    }

    @Test func nearestAnnouncedSeasonComesFirstEvenIfItAlreadyStarted() throws {
        let json = """
        {"id":10,"name":"Show","firstAirDate":"2024-01-01","seasons":[
         {"id":50,"seasonNumber":0,"airDate":"2027-03-14"},
         {"id":11,"seasonNumber":1,"airDate":"2024-01-01"},
         {"id":33,"seasonNumber":3,"airDate":"2027-07-01"},
         {"id":22,"seasonNumber":2,"airDate":"2027-03-01"},
         {"id":44,"seasonNumber":4}],
         "nextEpisodeToAir":{"id":200,"seasonNumber":2,"episodeNumber":3,"airDate":"2027-03-15"}}
        """
        let series = try JSONDecoder().decode(SeerrTVDetail.self, from: Data(json.utf8))
        let choices = CatalogSeasonSchedule.candidates(series: series, loaded: [:],
                                                       firstAirDay: ReleaseDay(series.firstAirDate), today: today)
        #expect(choices.map(\.seasonNumber) == [2, 3, 4])
    }

    @Test func failedWritesRemainRetryableAndRepeatsRequireOptIn() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = ReleaseCalendarHistory(defaults: defaults)
        let events = schedule([episode(1, "2027-03-14"), episode(2, "2027-03-22")]).episodes
        let first = try #require(events.first)
        let second = try #require(events.last)
        #expect(history.savedIDs.isEmpty)
        let partial = history.save(events + events, includingPrevious: false, today: today) { event in
            if event == second { throw CocoaError(.fileWriteUnknown) }
        }
        #expect(partial == .init(added: 1, failed: 1))
        let reopened = ReleaseCalendarHistory(defaults: defaults)
        #expect(reopened.savedIDs == [first.id])
        let retry = reopened.save(events, includingPrevious: false, today: today) { #expect($0 == second) }
        #expect(retry == .init(added: 1, skipped: 1))
        let repeatAdd = history.save(events, includingPrevious: true, today: today) { _ in }
        #expect(repeatAdd.added == 2)
        let stale = history.save([first], includingPrevious: true, today: second.day) { _ in Issue.record("Past event") }
        #expect(stale.failed == 1)
    }

    @Test func calendarLinkOpensCatalogWithOnlyThePublicTitleID() throws {
        let releases: [CatalogReleaseEvent.Kind] = [
            .movie([]), .episodes(season: 2, numbers: [1, 2]), .fullSeason(2),
            .premiere(season: 3), .premiere(season: nil)
        ]
        for kind in releases {
            let event = CatalogReleaseEvent(tmdbID: 42, day: today, kind: kind)
            let link = try #require(event.titleLink)
            let url = try #require(link.url(host: "share.example.com"))
            let movie = kind == .movie([])
            #expect(url.absoluteString == (movie ? "mediaflow://catalog/v1/movie?tmdb=42" : "mediaflow://catalog/v1/series?tmdb=42"))
            #expect(DeepLinkRequest.Destination.parse(url) == .sharedTitle(link))
            let media = try #require(SharedTitleLink.parse(url)?.catalogMedia)
            #expect(media.id == 42)
            #expect(media.mediaType == (movie ? .movie : .tv))
            #expect(link.libraryItem == nil)
        }
        let library = try #require(URL(string: "mediaflow://share/v1/movie?tmdb=42"))
        #expect(SharedTitleLink.parse(library)?.catalogMedia == nil)
        #expect(SharedTitleLink(catalog: .movie, tmdbID: 0) == nil)
    }

    @Test(arguments: [
        "mediaflow://catalog/v1/movie?tmdb=-1",
        "mediaflow://catalog/v1/movie?tmdb=1&tmdb=2",
        "mediaflow://catalog/v1/movie?tmdb=42&imdb=tt0000042",
        "mediaflow://catalog/v1/movie?tmdb=42&autoplay=true",
        "mediaflow://catalog/v1/movie?tmdb=42&server=example",
        "mediaflow://catalog/v1/episode?tmdb=4",
        "mediaflow://catalog:80/v1/movie?tmdb=4",
        "mediaflow://catalog/v1/series?tmdb=%34%32",
        "mediaflow://catalog/v1/series?tmdb=42#fragment"
    ])
    func calendarLinkRejectsUnexpectedPayloads(_ raw: String) throws {
        let url = try #require(URL(string: raw))
        #expect(DeepLinkRequest.Destination.parse(url) == nil)
    }

    @Test func reminderUsesPreviousLocalMorningAcrossDSTAndYearBoundaries() throws {
        for (zone, release, morning) in [
            ("America/Los_Angeles", "2027-03-14", "2027-03-13T17:00:00Z"),
            ("America/Los_Angeles", "2027-03-15", "2027-03-14T16:00:00Z"),
            ("America/Los_Angeles", "2027-11-08", "2027-11-07T17:00:00Z"),
            ("Pacific/Kiritimati", "2027-01-01", "2026-12-30T19:00:00Z")
        ] {
            let day = try #require(ReleaseDay(release))
            let timeZone = try #require(TimeZone(identifier: zone))
            let event = CatalogReleaseEvent(tmdbID: 11, day: day, kind: .movie([]))
            let expected = try #require(ISODateParser.parse(morning))
            #expect(event.reminderDate(in: timeZone) == expected)
        }
    }

    #if os(iOS)
    @Test func eventKitDraftIsAllDayAndContainsOnlyPublicMetadata() throws {
        let calendar = ReleaseCalendarStore()
        let event = try #require(schedule([episode(1, "2027-03-14T00:00:00Z")]).episodes.first)
        let morning = try #require(event.reminderDate())
        let draft = try calendar.makeEvent(event, title: "Test", now: morning.addingTimeInterval(-1))
        #expect(draft.isAllDay)
        #expect(draft.title == "Test · S2, E1")
        #expect(draft.url?.absoluteString == "mediaflow://catalog/v1/series?tmdb=10")
        #expect(draft.notes == nil && draft.location == nil)
        #expect(draft.alarms?.count == 1)
        let alarm = try #require(draft.alarms?.first)
        #expect(draft.startDate.addingTimeInterval(alarm.relativeOffset) == morning)
        #expect(ReleaseDay(now: draft.startDate) == today)
        #expect(ReleaseDay(now: draft.endDate) == today)
        #expect(ReleaseDay(now: draft.endDate.addingTimeInterval(1)).isoDate == "2027-03-15")
    }

    @Test func disabledAndExpiredRemindersLeaveLinkAndDateIntact() throws {
        let calendar = ReleaseCalendarStore()
        let event = CatalogReleaseEvent(tmdbID: 11, day: today, kind: .movie([]))
        let morning = try #require(event.reminderDate())
        for draft in [
            try calendar.makeEvent(event, title: "Movie", remindDayBefore: false, now: morning.addingTimeInterval(-1)),
            try calendar.makeEvent(event, title: "Movie", now: morning),
            try calendar.makeEvent(event, title: "Movie", now: morning.addingTimeInterval(86_400))
        ] {
            #expect(!draft.hasAlarms)
            #expect(draft.url?.absoluteString == "mediaflow://catalog/v1/movie?tmdb=11")
            #expect(ReleaseDay(now: draft.startDate) == today)
        }
    }
    #endif
}
