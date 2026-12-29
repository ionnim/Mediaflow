import AetherEngine
import Foundation
import Synchronization
import Testing
@testable import Mediaflow

@MainActor
struct WatchlistTests {
    #if os(iOS) || os(tvOS)
    @Test func removingOneCardKeepsTheFilteredGridAndProtectsANewSave() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (container, app) = try premiereFixture(defaults: defaults)
        let owner = try #require(app.profileKey)
        let title = try catalogTitle(type: .movie, tmdbID: 42)
        let other = try catalogTitle(type: .tv, tmdbID: 42)
        try container.setWatchlisted(true, title: title, for: owner)
        try container.setWatchlisted(true, title: other, for: owner)
        func lookup(_ revision: Int = 0) throws -> WatchlistView.LookupRequest {
            let state = try container.watchlistStore.state(for: owner)
            return .init(entries: state.changes.filter { $0.title != nil }, revision: revision)
        }
        let original = try lookup()
        let id = try #require(original.entries.first { $0.title == title }?.id)
        let removed = try container.removeWatchlistEntries([id], for: owner)
        #expect(removed == 1)
        let remaining = try lookup()
        #expect(remaining.entries.compactMap(\.title) == [other])
        #expect(original.covers(remaining))
        #expect(try !original.covers(lookup(1)))
        try container.setWatchlisted(true, title: title, for: owner)
        #expect(try container.removeWatchlistEntries([id], for: owner) == 0)
        #expect(try !original.covers(lookup()))
    }

    @Test func favoriteRemovalIsScopedAndReversible() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (container, app) = try premiereFixture(defaults: defaults)
        let profile = try #require(app.profileKey)
        let movie = JellyfinItem(id: "movie", name: "Film", type: .movie)
        var removed = FavoriteRemovals()
        func change(_ user: String, _ favorite: Bool) -> FavoriteChange {
            FavoriteChange(itemID: movie.id, serverID: profile.serverID, userID: user, isFavorite: favorite)
        }
        removed.apply(change("other", false), sessions: container.sessionRegistry)
        #expect(removed.isEmpty)
        removed.apply(change(profile.userID, false), sessions: container.sessionRegistry)
        #expect(removed.contains(movie, defaultServer: profile.serverID))
        #expect(!removed.contains(movie.stamped(serverID: "other"), defaultServer: profile.serverID))
        removed.apply(change(profile.userID, true), sessions: container.sessionRegistry)
        #expect(removed.isEmpty)
    }

    @Test func foregroundImportsCoalesceOnlyWhileRunningOrAfterSuccessForTheSameAccount() {
        let a = WatchlistRequestAccount(profile: profile, serverID: "seerr", userID: 1)
        let b = WatchlistRequestAccount(profile: profile, serverID: "seerr", userID: 2)
        var policy = WatchlistImportPolicy()
        let now = ContinuousClock.now
        func begin(_ account: WatchlistRequestAccount?, foreground: Bool, at time: ContinuousClock.Instant = .now) -> Bool {
            policy.begin(account, foreground: foreground, now: time)
        }
        #expect(begin(a, foreground: false))
        #expect(!begin(a, foreground: true))
        policy.finish(success: false)
        #expect(begin(a, foreground: true))
        policy.finish(success: true, now: now)
        #expect(!begin(a, foreground: true, at: now + .seconds(59)))
        #expect(begin(a, foreground: true, at: now + .seconds(60)))
        #expect(begin(b, foreground: true))
        policy.finish(success: true)
        #expect(begin(b, foreground: false))
        #expect(begin(nil, foreground: false))
        #expect(begin(b, foreground: true))
    }

    @Test func onlyFinishingTheMovieFiresTheCallbackOnce() throws {
        let suite = "watchlist.player.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = JellyfinPlaybackService(client: JellyfinClient(httpClient: HTTPClient()))
        var movie = JellyfinItem(id: "movie", name: "Film", type: .movie, runTimeTicks: 10_000_000_000)
        movie.setResumePosition(10_000_000_000)
        let player = PlayerViewModel(item: movie, startFromBeginning: true, playbackService: service,
                                     userID: profile.userID, preferences: PlaybackPreferences(store: defaults),
                                     engine: try AetherEngine())
        var finished: [String] = []
        player.onFinishedMovie = { finished.append($0.id) }
        player.playbackTime = 999
        #expect(!player.hasFinishedMovie)
        player.hasStartedPlaying = true
        player.playbackTime = 100
        #expect(!player.hasFinishedMovie)
        player.playbackTime = 999
        player.isPlayingPreroll = true
        #expect(!player.hasFinishedMovie)
        player.isPlayingPreroll = false
        player.stopPlayback()
        player.stopPlayback()
        #expect(finished == [movie.id])
    }

    @Test func onlyANewMovieCompletionRemovesTheCurrentSave() throws {
        let movie = try libraryTitle(type: .movie, tmdbID: 42)
        let series = try libraryTitle(type: .series, tmdbID: 42)
        let conflicting = try libraryTitle(type: .movie, tmdbID: 91)
        var state = WatchlistState()
        state.setSaved(true, title: movie, at: first)
        state.setSaved(true, title: series, at: first)
        let before = state

        state.removeFinishedMovie(movie, at: first)
        state.removeFinishedMovie(series, at: second)
        state.removeFinishedMovie(conflicting, at: second)
        #expect(state == before)
        let removed = state.removeFinishedMovie(movie, at: second)
        let repeated = state.removeFinishedMovie(movie, at: second)
        #expect(removed && !repeated)
        #expect(state.merging(before).changes.compactMap(\.title) == [series])

        state.setSaved(true, title: movie, at: second.addingTimeInterval(1))
        state.removeFinishedMovie(movie, at: second)
        #expect(state.isSaved(movie))
        state.removeFinishedMovie(movie, at: second.addingTimeInterval(2))
        #expect(!state.isSaved(movie))
        #expect(state.isSaved(series))
    }

    @Test func seriesFinaleRequiresACompleteRegularSeasonAndNoLaterSeason() throws {
        let last = JellyfinItem(id: "e2", name: "Finale", type: .episode, seriesId: "show", seasonId: "s1",
                                parentIndexNumber: 1, indexNumber: 2)
        let earlier = JellyfinItem(id: "e1", name: "Pilot", type: .episode, seriesId: "show", seasonId: "s1",
                                   parentIndexNumber: 1, indexNumber: 1)
        let extra = JellyfinItem(id: "extra", name: "Special", type: .episode, seriesId: "show",
                                 seasonId: "s0", parentIndexNumber: 0, indexNumber: 1)
        let s0 = JellyfinItem(id: "s0", name: "Specials", type: .season, indexNumber: 0)
        let s1 = JellyfinItem(id: "s1", name: "One", type: .season, indexNumber: 1)
        let s2 = JellyfinItem(id: "s2", name: "Two", type: .season, indexNumber: 2)
        func page(_ items: [JellyfinItem]) -> JellyfinItemsResponse {
            JellyfinItemsResponse(items: items, totalRecordCount: items.count)
        }
        let episodes = page([last, earlier])
        #expect(WatchlistFinale.confirmed(last, seasons: page([s1, s0]), episodes: episodes))
        #expect(!WatchlistFinale.confirmed(earlier, seasons: page([s1]), episodes: episodes))
        #expect(!WatchlistFinale.confirmed(last, seasons: page([s1, s2]), episodes: episodes))
        #expect(!WatchlistFinale.confirmed(extra, seasons: page([s0]), episodes: page([extra])))
        #expect(!WatchlistFinale.confirmed(last, seasons: page([s1]), episodes: .init(items: [last], totalRecordCount: 3)))
        #expect(!WatchlistFinale.confirmed(last, seasons: page([s1]), episodes: page([])))
        let scheduled = try JSONDecoder().decode(SeerrTVDetail.self, from: Data(
            #"{"id":42,"name":"Show","seasons":[{"id":1,"seasonNumber":1,"episodeCount":6}]}"#.utf8))
        #expect(WatchlistFinale.hasMoreEpisodes(after: last, in: scheduled))
        let nextSeason = try JSONDecoder().decode(SeerrTVDetail.self, from: Data(
            #"{"id":42,"name":"Show","seasons":[{"id":2,"seasonNumber":2,"airDate":"2027-01-02"}]}"#.utf8))
        let before = try #require(ReleaseDay("2027-01-01"))
        let premiere = try #require(ReleaseDay("2027-01-02"))
        #expect(!WatchlistFinale.hasMoreEpisodes(after: last, in: nextSeason, today: before))
        #expect(WatchlistFinale.hasMoreEpisodes(after: last, in: nextSeason, today: premiere))
    }

    @Test func episodeCompletionFiresOnlyForFinishedOnDemandContent() throws {
        let suite = "watchlist.player.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let episode = JellyfinItem(id: "e1", name: "One", type: .episode, seriesId: "show", seasonId: "s1",
                                   parentIndexNumber: 1, indexNumber: 1, runTimeTicks: 10_000_000_000)
        let player = PlayerViewModel(item: episode, startFromBeginning: true,
                                     playbackService: JellyfinPlaybackService(client: JellyfinClient(httpClient: HTTPClient())),
                                     userID: profile.userID, preferences: PlaybackPreferences(store: defaults),
                                     engine: try AetherEngine())
        var completions = 0
        var exits: [String] = []
        player.onFinishedEpisode = { _ in completions += 1 }
        player.onFinishedEpisodeAtExit = { exits.append($0.id) }
        player.hasStartedPlaying = true
        player.playbackTime = 500
        #expect(player.completionHandler == nil)
        player.playbackTime = 999
        player.isPlayingPreroll = true
        #expect(player.completionHandler == nil)
        player.isPlayingPreroll = false
        player.nextEpisode = JellyfinItem(id: "e2", name: "Two", type: .episode, seriesId: "show",
                                         seasonId: "s1", parentIndexNumber: 1, indexNumber: 2)
        #expect(player.completionHandler == nil)
        player.nextEpisode = nil
        // The player can complete an item without exiting, e.g. a queue switch.
        player.completionHandler?(episode)
        #expect(completions == 1)
        #expect(exits.isEmpty)
        player.stopPlayback()
        player.stopPlayback()
        #expect(completions == 2)
        #expect(exits == ["e1"])
    }

    @Test func onlyDatedFutureReturningSeasonsAreAnnouncedOncePerAccount() throws {
        let suite = "watchlist.premieres.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = SeerrNotificationPreferences(defaults: defaults)
        let inbox = SeasonPremiereInbox(preferences: preferences)
        let owner = WatchlistRequestAccount(profile: profile, serverID: "catalog", userID: 7)
        let other = WatchlistRequestAccount(profile: profile, serverID: "catalog", userID: 8)
        let today = try #require(ReleaseDay("2027-01-01"))
        let data = Data(#"""
        {"id":42,"name":"Show","seasons":[
         {"id":0,"seasonNumber":0,"airDate":"2027-02-01"},
         {"id":1,"seasonNumber":1,"airDate":"2027-02-01"},
         {"id":2,"seasonNumber":2,"airDate":"2026-03-09"},
         {"id":3,"seasonNumber":3,"airDate":"2027-01-01"},
         {"id":4,"seasonNumber":4,"airDate":"2027-02-29"},
         {"id":5,"seasonNumber":5,"airDate":"2027-03-01"},
         {"id":6,"seasonNumber":6}],
         "nextEpisodeToAir":{"id":100,"episodeNumber":1,"seasonNumber":6,"airDate":"2027-05-01"}}
        """#.utf8)
        let series = try JSONDecoder().decode(SeerrTVDetail.self, from: data)
        let found = SeasonPremiere.upcoming(in: series, today: today)
        inbox.update(found + found, for: owner, today: today)
        #expect(inbox.unseen(for: other, today: today).isEmpty)
        #expect(inbox.unseen(for: owner, today: today).map(\.season) == [5, 6])
        inbox.acknowledge(["42-5"], for: owner)
        let relaunched = SeasonPremiereInbox(preferences: SeerrNotificationPreferences(defaults: defaults))
        relaunched.update(found, for: owner, today: today)
        #expect(relaunched.unseen(for: owner, today: today).map(\.season) == [6])
        relaunched.update(found, for: other, today: today)
        #expect(relaunched.unseen(for: other, today: today).count == 2)
        let weekly = try JSONDecoder().decode(SeerrTVDetail.self, from: Data(
            #"{"id":11,"name":"Show","nextEpisodeToAir":{"id":12,"episodeNumber":2,"seasonNumber":3,"airDate":"2027-07-07"}}"#.utf8))
        #expect(SeasonPremiere.upcoming(in: weekly, today: today).isEmpty)
    }

    @Test func premiereUsesTheCatalogDateLinkAndCalendarHistoryForThisSeason() throws {
        let day = try #require(ReleaseDay("2099-03-14"))
        let notice = SeasonPremiere(tmdbID: 42, title: "Series", year: nil, posterPath: nil,
                                    season: 3, day: day, onUserWatchlist: false)
        let event = notice.calendarEvent
        #expect(event.day == day && event.kind == .premiere(season: 3))
        #expect(event.titleLink?.catalogMedia?.stableKey == notice.media.stableKey)
        let firstEpisode = CatalogReleaseEvent(tmdbID: 42, day: day, kind: .episodes(season: 3, numbers: [1]))
        let suite = "watchlist.calendar.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        ReleaseCalendarHistory(defaults: defaults).record(event)
        let history = ReleaseCalendarHistory(defaults: defaults)
        #expect(history.savedIDs.contains(firstEpisode.id))
        #expect(!history.savedIDs.contains(CatalogReleaseEvent(tmdbID: 42, day: day, kind: .premiere(season: 2)).id))
    }

    @Test func premiereTapRenewsOldSavesAndKeepsTapOrderAcrossNetworkResponses() throws {
        let series = try libraryTitle(type: .series, tmdbID: 43)
        let movie = try catalogTitle(type: .movie, tmdbID: 42)
        let imported = try catalogTitle(type: .tv, tmdbID: 42)
        let requests = WatchlistRequest.titles(in: [request(1, type: .tv, at: "1970-01-01T00:01:40Z")], userID: 7)
        var old = WatchlistState()
        old.importRequests(requests)
        old.setSaved(true, title: series, at: first)
        old.setSaved(true, title: movie, at: second)
        let a = old.premiereChange(imported, saved: true, at: second.addingTimeInterval(1))
        let b = old.premiereChange(try catalogTitle(type: .tv, tmdbID: 43), saved: true, at: second.addingTimeInterval(2))
        var result = old.merging(b).merging(a)
        #expect(result == old.merging(a).merging(b))
        #expect(result.changes.compactMap(\.title) == [series, imported, movie])
        #expect(result.changes.allSatisfy { $0.isRequestImport != true })
        result.importRequests(requests)
        #expect(result.merging(old) == result)
        var removed = old
        removed.setSaved(false, title: series, at: second.addingTimeInterval(3))
        #expect(!removed.merging(b).isSaved(series))
    }

    @Test func premiereRetriesAndSwitchesDoNotDuplicateOrCrossProfiles() async throws {
        let suite = "watchlist.premieres.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let inbox = SeasonPremiereInbox(preferences: SeerrNotificationPreferences(defaults: defaults))
        let owner = WatchlistRequestAccount(profile: profile, serverID: "catalog", userID: 7)
        let event = SeasonPremiere(tmdbID: 1, title: "Test", year: nil, posterPath: nil, season: 3,
                                   day: try #require(ReleaseDay("2099-01-01")), onUserWatchlist: false)
        inbox.update([event], for: owner, today: ReleaseDay())
        var posted = 0
        var saved = false
        do {
            try await inbox.setSaved(true, notice: event, for: owner, isCurrent: { true }, changeRemote: { throw URLError(.notConnectedToInternet) },
                                 saveLocal: { saved = true })
            Issue.record("Unexpected successful save")
        } catch { }
        #expect(!saved && inbox.saving.isEmpty && !inbox.savedInSeerr(event))
        do {
            try await inbox.setSaved(true, notice: event, for: owner, isCurrent: { true }, changeRemote: { posted += 1; return true },
                                 saveLocal: { throw URLError(.cannotWriteToFile) })
            Issue.record("Unexpected successful save")
        } catch { }
        try await inbox.setSaved(true, notice: event, for: owner, isCurrent: { true }, changeRemote: { posted += 1; return true },
                             saveLocal: { saved = true })
        #expect(saved && posted == 1)
        let other = WatchlistRequestAccount(profile: profile, serverID: "catalog", userID: 8)
        inbox.updateSeerrSave(false, for: event, owner: other)
        #expect(inbox.savedInSeerr(event))
        inbox.updateSeerrSave(false, for: event, owner: owner)
        #expect(!inbox.savedInSeerr(event))
        inbox.updateSeerrSave(true, for: event, owner: owner)
        #expect(inbox.savedInSeerr(event))
        inbox.reset()
        inbox.update([event], for: owner, today: ReleaseDay())
        saved = false
        do {
            try await inbox.setSaved(true, notice: event, for: owner, isCurrent: { true }, changeRemote: { inbox.reset(); return true },
                                 saveLocal: { saved = true })
            Issue.record("Save followed a profile switch")
        } catch is CancellationError { }
        #expect(!saved)
    }

    @Test func premiereUndoRetriesKeepTheButtonAndNeverDeleteAnIndependentStar() async throws {
        let suite = "watchlist.undo.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let inbox = SeasonPremiereInbox(preferences: SeerrNotificationPreferences(defaults: defaults))
        let owner = WatchlistRequestAccount(profile: profile, serverID: "catalog", userID: 7)
        let event = SeasonPremiere(tmdbID: 42, title: "Test", year: nil, posterPath: nil, season: 2,
                                   day: try #require(ReleaseDay("2099-01-01")), onUserWatchlist: false)
        let title = try #require(event.bookmark)
        inbox.update([event], for: owner, today: ReleaseDay())
        var state = WatchlistState()
        try await inbox.setSaved(true, notice: event, for: owner, isCurrent: { true }, changeRemote: { true }) {
            state.setSaved(true, title: title, at: self.first)
        }
        do {
            try await inbox.setSaved(false, notice: event, for: owner, isCurrent: { true }, changeRemote: {
                throw URLError(.notConnectedToInternet)
            }, saveLocal: { Issue.record("Removal after network failure") })
            Issue.record("Unexpected successful removal")
        } catch { }
        #expect(inbox.isSaved(event, in: state) && inbox.saving.isEmpty)
        do {
            try await inbox.setSaved(false, notice: event, for: owner, isCurrent: { true }, changeRemote: { true }) {
                throw URLError(.cannotWriteToFile)
            }
            Issue.record("Unexpected successful removal")
        } catch { }
        #expect(!inbox.savedInSeerr(event) && inbox.isSaved(event, in: state))
        try await inbox.setSaved(false, notice: event, for: owner, isCurrent: { true }, changeRemote: {
            Issue.record("Duplicate DELETE")
            return false
        }) {
            state.setSaved(false, title: title, at: self.second)
        }
        #expect(!inbox.isSaved(event, in: state))
        inbox.updateSeerrSave(true, for: event, owner: owner)
        state.setSaved(true, title: title, at: second)
        try await inbox.setSaved(false, notice: event, for: owner, isCurrent: { true }, changeRemote: {
            Issue.record("Deleted a manually added star")
            return false
        }) {
            state.setSaved(false, title: title, at: self.second)
        }
        #expect(!inbox.isSaved(event, in: state) && inbox.savedInSeerr(event))
    }

    #if os(iOS)
    @Test func widgetChecksSavedTitlesInOneBatchAndKeepsOnlyExactMatches() async throws {
        let suite = "watchlist.batch.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (container, app) = try premiereFixture(defaults: defaults)
        let viewer = try #require(app.profileKey)
        let other = ProfileKey(serverID: viewer.serverID, userID: "other")
        var state = WatchlistState()
        for i in 1...8 {
            let item = JellyfinItem(id: "widget-\(i)", name: "Фильм \(i)", type: .movie)
            let title = try #require(WatchlistTitle(item: item, profile: viewer, tmdbID: i))
            state.setSaved(true, title: title, at: Date(timeIntervalSince1970: Double(i)))
        }
        PremiereFixtureHTTP.batches.withLock { $0.removeAll() }
        let matches = await container.savedLibraryMatches(state.changes, for: viewer, query: WidgetSession.watchlistQuery)
        let items = state.changes.compactMap { matches[$0.id]?.item }
        #expect(items.map(\.id) == ["widget-8", "widget-1"])
        #expect(items.first?.imageTags?.primary == "cover")
        let foreign = await container.savedLibraryMatches(state.changes, for: other, query: WidgetSession.watchlistQuery)
        #expect(foreign.isEmpty)
        let batches = PremiereFixtureHTTP.batches.withLock { $0 }
        #expect(batches.count == 1)
        #expect(Set(batches.first ?? []) == Set((1...8).map { "widget-\($0)" }))
    }
    #endif

    @Test func catalogOnlySavesOpenWithoutAPreliminaryLibrarySearch() async throws {
        let suite = "watchlist.routes.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (container, app) = try premiereFixture(defaults: defaults)
        let viewer = try #require(app.profileKey)
        // The fixture would return the same series from Jellyfin if the shelf searched
        // before opening its exact Catalog destination. The detail page owns that check.
        let series = try catalogTitle(type: .tv, tmdbID: 43)
        let movie = try catalogTitle(type: .movie, tmdbID: 43)
        for title in [series, movie] {
            guard case .catalog(let media) = await container.watchlistDestination(for: title, profile: viewer) else {
                Issue.record("Expected an immediate Catalog route")
                return
            }
            #expect(media.id == 43)
            #expect(media.mediaType == (title.type == .series ? .tv : .movie))
        }
        let other = ProfileKey(serverID: viewer.serverID, userID: "other")
        #expect(await container.watchlistDestination(for: movie, profile: other) == nil)

        let known = try #require(WatchlistTitle(item: JellyfinItem(id: "show", name: "Сериал", type: .series),
                                               profile: viewer, tmdbID: 42))
        guard case .library(let saved) = await container.watchlistDestination(for: known, profile: viewer) else {
            Issue.record("A saved Jellyfin ID should still open directly")
            return
        }
        #expect(saved.id == "show")
        app.disconnectSeerr()
        guard case .library(let match) = await container.watchlistDestination(for: series, profile: viewer) else {
            Issue.record("Jellyfin-only profiles still need the exact provider lookup")
            return
        }
        #expect(match.id == "fav")
        #expect(await container.watchlistDestination(for: movie, profile: viewer) == nil)
    }

    @Test func premieresUseOnlyOwnRequestsFavoritesAndBookmarksAndPostOnlyToWatchlist() async throws {
        let suite = "watchlist.integration.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        PremiereFixtureHTTP.reset()
        let (container, app) = try premiereFixture(defaults: defaults)
        defer { withExtendedLifetime(app) {} }
        let account = try #require(container.watchlistRequestAccount)
        let requested = try catalogTitle(type: .tv, tmdbID: 42)
        let manual = try catalogTitle(type: .tv, tmdbID: 44)
        try container.setWatchlisted(true, title: manual, for: account.profile)
        try container.setWatchlisted(true, title: requested, for: account.profile)
        try container.setWatchlisted(false, title: requested, for: account.profile)
        var ids = Set<Int>()
        let imported = await container.refreshWatchlistRequests(for: account, requestedSeries: &ids)
        #expect(imported && ids == [42])
        await container.refreshSeasonPremieres(for: account, requested: ids)
        let notices = container.pendingSeasonPremieres
        #expect(notices.map(\.tmdbID) == [42, 43, 44])
        #expect(try !container.watchlistStore.state(for: account.profile).isSaved(requested))
        let notice = try #require(notices.first { $0.tmdbID == 42 })
        try await container.setSeasonPremiereSaved(true, notice: notice, for: account)
        try await container.setSeasonPremiereSaved(true, notice: notice, for: account)
        #expect(try container.watchlistStore.state(for: account.profile).isSaved(requested))
        let favorite = try #require(notices.first { $0.tmdbID == 43 })
        try await container.setSeasonPremiereSaved(true, notice: favorite, for: account)
        #expect(PremiereFixtureHTTP.writes == ["/api/v1/watchlist"])
        let existing = try #require(notices.first { $0.tmdbID == 44 })
        try await container.setSeasonPremiereSaved(true, notice: existing, for: account)
        let promoted = try WatchlistStore(defaults: defaults).state(for: account.profile)
        #expect(promoted.changes.compactMap { $0.title?.tmdbID } == [44, 43, 42])
        try await container.setSeasonPremiereSaved(true, notice: existing, for: account)
        #expect(try container.watchlistStore.state(for: account.profile) == promoted)
        try await container.setSeasonPremiereSaved(false, notice: existing, for: account)
        try await container.setSeasonPremiereSaved(false, notice: existing, for: account)
        try await container.setSeasonPremiereSaved(false, notice: favorite, for: account)
        let afterUndo = try WatchlistStore(defaults: defaults).state(for: account.profile)
        #expect(afterUndo.changes.compactMap { $0.title?.tmdbID } == [42])
        #expect(container.myRequestsWatcher.premieres.savedInSeerr(favorite))
        #expect(!container.myRequestsWatcher.premieres.savedInSeerr(existing))
        try await container.setSeasonPremiereSaved(true, notice: existing, for: account)
        let expectedWrites = ["/api/v1/watchlist", "/api/v1/watchlist", "/api/v1/watchlist/44", "/api/v1/watchlist"]
        #expect(PremiereFixtureHTTP.writes == expectedWrites)
        let episode = JellyfinItem(id: "e2", name: "Finale", type: .episode, seriesId: "show", seasonId: "s1",
                                   parentIndexNumber: 1, indexNumber: 2)
        // A simulated viewing must finish strictly after the save, even when the test
        // performs several changes within the same millisecond.
        let finishedAt = Date.now.addingTimeInterval(3600)
        let task = container.watchlistEpisodeDidFinish(episode, from: account.profile, for: account.profile,
                                                       finishedAt: finishedAt)
        try await #require(task).value
        #expect(try !WatchlistStore(defaults: defaults).state(for: account.profile).isSaved(requested))
        #expect(try container.watchlistStore.state(for: account.profile).isSaved(manual))
        #expect(PremiereFixtureHTTP.writes == expectedWrites)
        container.myRequestsWatcher.setEnabled(false)
        #expect(container.pendingSeasonPremieres.isEmpty)
        app.disconnectSeerr()
        try container.setWatchlisted(true, title: requested, for: account.profile)
        let jellyfinOnly = container.watchlistEpisodeDidFinish(episode, from: account.profile, for: account.profile,
                                                               finishedAt: finishedAt.addingTimeInterval(3600))
        try await #require(jellyfinOnly).value
        #expect(try !container.watchlistStore.state(for: account.profile).isSaved(requested))
        #expect(PremiereFixtureHTTP.writes == expectedWrites)
    }

    @Test func finishingARequestedMovieKeepsItOutOfTheNextImport() throws {
        let requests = WatchlistRequest.titles(in: [request(1, type: .movie, at: "1970-01-01T00:01:40Z")], userID: 7)
        let movie = try libraryTitle(type: .movie, tmdbID: 42)
        let unverified = try libraryTitle(type: .movie)
        var state = WatchlistState()
        state.importRequests(requests)
        state.removeFinishedMovie(unverified, at: second)
        #expect(state.isSaved(movie))
        state.removeFinishedMovie(movie, at: second)
        state.importRequests(requests)
        #expect(!state.hasSavedTitles)
        #expect(state.changes.first?.aliases == movie.aliases.sorted())
    }

    @Test func autoRemovalIsOptOutPerProfileAndOlderCloudRecordsKeepTheLocalChoice() throws {
        let scope = "watchlist-\(UUID()):viewer"
        let other = "watchlist-\(UUID()):other"
        let synced = "watchlist-\(UUID()):synced"
        #expect(HomeRowConfig.autoRemoveWatchedMovies(scope: scope))
        HomeRowConfig.setAutoRemoveWatchedMovies(false, scope: scope)
        let payload = ProfileHomeStore.collect(scope: scope, stamp: second)
        let data = try JSONEncoder().encode(payload)
        ProfileHomeStore.apply(try JSONDecoder().decode(ProfileHomePayload.self, from: data), scope: synced)
        #expect(!HomeRowConfig.autoRemoveWatchedMovies(scope: synced))
        ProfileHomeStore.copy(fromScope: scope, toScope: other)
        #expect(HomeRowConfig.autoRemoveWatchedMovies(scope: other))
        var old = payload
        old.autoRemoveWatchedMovies = nil
        ProfileHomeStore.apply(old, scope: synced)
        #expect(!HomeRowConfig.autoRemoveWatchedMovies(scope: synced))
    }

    @Test func completionRespectsTheToggleAndTheProfileThatStartedPlayback() throws {
        let suite = "watchlist.tests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = DependencyContainer(keychainService: KeychainService(service: suite), defaults: defaults)
        let app = AppState()
        container.appState = app
        let server = JellyfinServer(id: suite, name: "Test", url: try #require(URL(string: "https://jf.example")), version: "10.10")
        let owner = ProfileKey(serverID: server.id, userID: "owner")
        let other = ProfileKey(serverID: server.id, userID: "other")
        func activate(_ key: ProfileKey) {
            app.setAuthenticated(server: server, user: JellyfinUser(
                id: key.userID, name: key.userID, serverID: server.id, hasPassword: true, primaryImageTag: nil, policy: nil))
        }
        let item = JellyfinItem(id: "movie", name: "Movie", type: .movie)
        let movie = try #require(WatchlistTitle(item: item, profile: owner))
        var saved = WatchlistState()
        saved.setSaved(true, title: movie, at: first)
        try container.watchlistStore.replace(saved, for: owner)
        activate(owner)
        HomeRowConfig.setAutoRemoveWatchedMovies(false, scope: owner.storageScope)
        container.watchlistMovieDidFinish(item, from: owner, for: owner)
        #expect(try container.watchlistStore.state(for: owner) == saved)
        HomeRowConfig.setAutoRemoveWatchedMovies(true, scope: owner.storageScope)
        activate(other)
        container.watchlistMovieDidFinish(item, from: owner, for: owner)
        activate(owner)
        container.watchlistMovieDidFinish(item, from: other, for: owner)
        #expect(try container.watchlistStore.state(for: owner) == saved)
        container.watchlistMovieDidFinish(item, from: owner, for: owner)
        #expect(try !WatchlistStore(defaults: defaults).state(for: owner).isSaved(movie))
    }
    #endif

    private let profile = ProfileKey(serverID: "server", userID: "viewer")
    private let first = Date(timeIntervalSince1970: 100)
    private let second = Date(timeIntervalSince1970: 200)

    @Test func matchesOnlyTheSameTypeAndVerifiedIdentity() throws {
        let movie = try libraryTitle(type: .movie, tmdbID: 42)
        let catalogMovie = try catalogTitle(type: .movie, tmdbID: 42)
        let catalogSeriesWithSameID = try catalogTitle(type: .tv, tmdbID: 42)
        let unrelatedMovieWithSameTitle = try catalogTitle(type: .movie, tmdbID: 91)
        var state = WatchlistState()

        state.setSaved(true, title: movie, at: first)

        #expect(state.isSaved(catalogMovie))
        #expect(!state.isSaved(catalogSeriesWithSameID))
        #expect(!state.isSaved(unrelatedMovieWithSameTitle))

        state.setSaved(true, title: catalogMovie, at: second)
        #expect(state.changes.count == 1)
        #expect(state.changes.first?.changedAt == first)
    }

    @Test func bulkRemovalKeepsEntriesOutsideTheConfirmedSnapshot() throws {
        let movie = try libraryTitle(type: .movie, tmdbID: 42)
        let series = try libraryTitle(type: .series, tmdbID: 52)
        let catalogOnly = try catalogTitle(type: .movie, tmdbID: 69)
        var state = WatchlistState()
        state.setSaved(true, title: movie, at: first)
        state.setSaved(true, title: series, at: first)
        state.setSaved(true, title: catalogOnly, at: first)
        let watchedIDs = Set(state.changes.filter { $0.title == movie || $0.title == series }.map(\.id))
        let before = state

        state.setSaved(false, title: series, at: second)
        state.setSaved(true, title: series, at: second)
        let removed = state.removeSaved(ids: watchedIDs, at: second)

        #expect(removed == 1)
        #expect(state.changes.compactMap(\.title) == [series, catalogOnly])
        #expect(!state.isSaved(movie))
        #expect(!state.merging(before).isSaved(movie))
        #expect(!before.merging(state).isSaved(movie))
        #expect(state.removeSaved(ids: watchedIDs, at: second) == 0)
    }

    @Test func bulkRemovalKeepsConfirmedAliasesAndBlocksReimport() throws {
        let partial = try libraryTitle(type: .movie)
        let full = try libraryTitle(type: .movie, tmdbID: 42)
        let requests = WatchlistRequest.titles(in: [request(1, type: .movie, at: "2026-12-05T13:00:00Z")], userID: 7)
        var state = WatchlistState()
        state.setSaved(true, title: partial, at: first)
        state.reconcile(full)
        let confirmed = try #require(state.changes.first)
        #expect(state.hasSavedTitles)

        #expect(state.removeSaved(ids: [confirmed.id], at: second) == 1)
        #expect(!state.hasSavedTitles)
        #expect(state.changes.first?.aliases == confirmed.aliases)
        state.importRequests(requests)
        #expect(!state.isSaved(full))
        #expect(state.changes.count == 1)
    }

    @Test func sortsBySaveTimeAndMergesRemovalsAlongsideOtherTitles() throws {
        let movie = try libraryTitle(type: .movie, tmdbID: 42)
        let series = try libraryTitle(type: .series, tmdbID: 42)
        let catalogMovie = try catalogTitle(type: .movie, tmdbID: 42)
        var deviceOne = WatchlistState()
        var deviceTwo = WatchlistState()
        deviceOne.setSaved(true, title: movie, at: first)
        deviceOne.setSaved(true, title: series, at: second)
        deviceTwo.setSaved(true, title: catalogMovie, at: first)
        deviceTwo.setSaved(false, title: catalogMovie, at: second)

        #expect(deviceOne.changes.compactMap(\.title) == [series, movie])
        let merged = deviceOne.merging(deviceTwo)
        #expect(merged == deviceTwo.merging(deviceOne))
        #expect(merged == merged.merging(deviceOne))
        #expect(merged.changes.compactMap(\.title) == [series])

        var resaved = merged
        resaved.setSaved(true, title: movie, at: first)
        #expect(resaved.merging(deviceTwo).changes.compactMap(\.title) == [movie, series])
    }

    @Test func fullLibraryDetailCanReconcileTwoOlderSaves() throws {
        let partial = try libraryTitle(type: .movie)
        let full = try libraryTitle(type: .movie, tmdbID: 42)
        let catalogMovie = try catalogTitle(type: .movie, tmdbID: 42)
        var state = WatchlistState()
        state.setSaved(true, title: partial, at: first)
        state.setSaved(true, title: catalogMovie, at: second)
        #expect(state.changes.count == 2)

        state.reconcile(full)
        #expect(state.changes.count == 1)
        #expect(state.isSaved(partial))
        #expect(state.isSaved(catalogMovie))
        #expect(state.changes.first?.changedAt == second)

        state.setSaved(false, title: partial, at: second)
        #expect(!state.isSaved(catalogMovie))
    }

    @Test func importsOnlyOwnRequestsOncePerFilmOrSeriesInRequestOrder() throws {
        let requests = [
            request(1, type: .tv, at: "2026-12-05T13:00:00.123Z"),
            request(2, type: .movie, at: "2026-12-05T12:00:00Z"),
            request(3, type: .tv, at: "2026-12-05T11:00:00Z"),
            request(4, type: .movie, at: "2026-12-05T10:00:00Z", userID: 8, tmdbID: 43),
            request(5, type: .person, at: "2026-12-05T09:00:00Z"),
            request(6, type: .tv, at: "2026-12-05T08:00:00Z", tmdbID: 0)
        ]
        let own = WatchlistRequest.titles(in: requests, userID: 7)
        var state = WatchlistState()
        state.importRequests(own)

        #expect(state.changes.compactMap { $0.title?.type } == [.series, .movie])
        #expect(state.changes.map(\.changedAt) == own.map(\.createdAt))
        #expect(state.changes.first?.changedAt == ISODateParser.parse("2026-12-05T13:00:00.123Z"))
        var refreshed = state
        refreshed.importRequests(own)
        #expect(refreshed == state)
    }

    @Test func requestEnrichmentKeepsTheCardIdentityAndDate() throws {
        let requests = WatchlistRequest.titles(in: [request(1, type: .movie, at: "2026-12-05T13:00:00Z")], userID: 7)
        let title = try #require(requests.first?.title)
        var state = WatchlistState()
        state.importRequests(requests)
        let initialChange = try #require(state.changes.first)
        let placeholder = state
        #expect(state.needsRequestDetails(for: title))

        state.importRequests(requests, details: [.stub(tmdbID: 42, mediaType: .movie, title: "Test Film")])

        #expect(!state.needsRequestDetails(for: title))
        #expect(state.changes.first?.title?.name == "Test Film")
        #expect(state.changes.first?.id == initialChange.id)
        #expect(state.changes.first?.changedAt == initialChange.changedAt)
        #expect(placeholder.merging(state) == state)
        #expect(state.merging(placeholder) == state)

        var translated = placeholder
        translated.importRequests(requests, details: [.stub(tmdbID: 42, mediaType: .movie, title: "Тестовый фильм")])
        #expect(state.merging(translated) == translated.merging(state))
    }

    @Test func explicitSavesAndRemovalsSurviveRequestRefreshAndSync() throws {
        let title = try libraryTitle(type: .movie, tmdbID: 42)
        let requests = WatchlistRequest.titles(in: [request(1, type: .movie, at: "2026-12-05T13:00:00Z")], userID: 7)
        let details = [SeerrMedia.stub(tmdbID: 42, mediaType: .movie, title: "Test Film")]
        var remote = WatchlistState()
        remote.importRequests(requests, details: details)
        var local = WatchlistState()
        local.setSaved(true, title: title, at: first)

        local.importRequests(requests, details: details)
        #expect(local.changes.first?.changedAt == first)
        #expect(local.merging(remote) == local)
        local.setSaved(false, title: title, at: second)
        local.importRequests(requests, details: details)

        #expect(!local.isSaved(title))
        #expect(local.merging(remote) == local)
        #expect(remote.merging(local) == local)

        var removedWhileLoading = remote
        removedWhileLoading.setSaved(false, title: title, at: second)
        removedWhileLoading.importRequests(requests, details: details)
        #expect(!removedWhileLoading.isSaved(title))

        local.setSaved(true, title: title, at: second)
        #expect(local.isSaved(title))
    }

    @Test func persistsAcrossStoreInstancesAndKeepsUsersAndServersSeparate() throws {
        let suite = "watchlist.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let movie = try libraryTitle(type: .movie)
        var state = WatchlistState()
        state.setSaved(true, title: movie, at: first)
        try WatchlistStore(defaults: defaults).replace(state, for: profile)

        let relaunched = WatchlistStore(defaults: defaults)
        #expect(try relaunched.state(for: profile).isSaved(movie))
        #expect(try relaunched.state(for: .init(serverID: profile.serverID, userID: "other")).changes.isEmpty)
        #expect(try relaunched.state(for: .init(serverID: "other", userID: profile.userID)).changes.isEmpty)

        state.setSaved(false, title: movie, at: second)
        try relaunched.replace(state, for: profile)
        #expect(try !WatchlistStore(defaults: defaults).state(for: profile).isSaved(movie))
    }

    @Test func failedReadPreservesTheExistingCopy() throws {
        let suite = "watchlist.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "watchlist.v1.\(profile.storageScope)"
        let damaged = Data("damaged".utf8)
        defaults.set(damaged, forKey: key)
        let store = WatchlistStore(defaults: defaults)

        #expect(throws: DecodingError.self) { try store.replace(WatchlistState(), for: profile) }
        #expect(defaults.data(forKey: key) == damaged)
    }

    @Test func cloudPayloadRoundTripsWithTheProfileAndRemoval() throws {
        let title = try catalogTitle(type: .tv, tmdbID: 42)
        var state = WatchlistState()
        state.setSaved(true, title: title, at: first)
        state.setSaved(false, title: title, at: second)
        let payload = ProfileSyncPayload.watchlist(.init(updatedAt: second, state: state))
        let recordName = CloudSyncRecordName.profile(payload.kind, profile)

        #expect(CloudSyncRecordName.profileRecord(fromRecordName: recordName)?.key == profile)
        #expect(try ProfileSyncPayload.decode(payload.encoded(), kind: .watchlist) == payload)
    }

    private func libraryTitle(type: ItemType, tmdbID: Int? = nil) throws -> WatchlistTitle {
        try #require(WatchlistTitle(item: JellyfinItem(id: "item", name: "Same title", type: type),
                                    profile: profile, tmdbID: tmdbID))
    }

    private func catalogTitle(type: SeerrMediaType, tmdbID: Int) throws -> WatchlistTitle {
        try #require(WatchlistTitle(catalog: .stub(tmdbID: tmdbID, mediaType: type), name: "Same title",
                                    year: nil, posterPath: nil))
    }

    private func request(_ id: Int, type: SeerrMediaType, at date: String, userID: Int = 7, tmdbID: Int = 42) -> SeerrRequest {
        let user = SeerrUser(id: userID, email: nil, username: nil, displayName: nil, avatar: nil, userType: nil,
                             requestCount: nil, permissions: nil)
        let media = SeerrRequestMedia(id: nil, tmdbId: tmdbID, mediaType: type, status: nil, serviceId: nil, jellyfinMediaId: nil)
        return SeerrRequest(id: id, status: .pendingApproval, createdAt: date, updatedAt: nil, type: type, is4k: nil,
                            media: media, seasons: nil, requestedBy: user, serverId: nil, profileId: nil,
                            rootFolder: nil, languageProfileId: nil, tags: nil)
    }
}

#if os(iOS) || os(tvOS)
private nonisolated struct PremiereFixtureKeychain: KeychainServiceProtocol {
    let servers: Data
    func save(_ data: Data, for key: String) throws {}
    func save(_ string: String, for key: String) throws {}
    func loadData(for key: String) throws -> Data? { key == KeychainKeys.knownServers ? servers : nil }
    func loadString(for key: String) throws -> String? {
        if key == KeychainKeys.activeServerID { return "fixture" }
        if key == KeychainKeys.userID(serverID: "fixture") { return "viewer" }
        return nil
    }
    func delete(for key: String) throws {}
    func deleteAll() throws {}
}

@MainActor
private func premiereFixture(defaults: UserDefaults) throws -> (DependencyContainer, AppState) {
    let server = JellyfinServer(id: "fixture", name: "Test", url: URL(string: "https://premieres.example")!, version: "10.10")
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [PremiereFixtureHTTP.self]
    let client = HTTPClient(session: URLSession(configuration: config), recordsDiagnostics: false)
    let keys = PremiereFixtureKeychain(servers: try JSONEncoder().encode([server]))
    let container = DependencyContainer(keychainService: keys, httpClient: client, seerrHTTPClient: client, defaults: defaults)
    let app = AppState()
    container.appState = app
    container.sessionRegistry.apply(active: (server, "viewer"), secondaries: [], baseURL: { $0.url })
    container.jellyfinClient.baseURL = server.url
    app.setAuthenticated(server: server, user: JellyfinUser(id: "viewer", name: "Test", serverID: server.id,
                                                           hasPassword: false, primaryImageTag: nil, policy: nil))
    let user = SeerrUser(id: 7, email: nil, username: nil, displayName: nil, avatar: nil, userType: nil,
                         requestCount: nil, permissions: nil)
    let catalog = SeerrServer(id: "catalog", url: server.url)
    container.seerrClient.serverID = catalog.id
    container.seerrClient.baseURL = server.url
    app.setSeerrConnected(server: catalog, user: user, publicSettings: nil, for: container.activeProfileRef())
    container.wireMyRequestsWatcher()
    app.isLoading = false
    return (container, app)
}

private nonisolated final class PremiereFixtureHTTP: URLProtocol, @unchecked Sendable {
    private static let log = Mutex<[String]>([])
    static let batches = Mutex<[[String]]>([])
    static var writes: [String] { log.withLock { $0 } }
    static func reset() { log.withLock { $0 = [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        if request.httpMethod != "GET" { Self.log.withLock { $0.append(url.path) } }
        let body: String
        switch url.path {
        case "/Users/viewer/Items", "/Items":
            if let ids = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name.lowercased() == "ids" })?.value, ids.contains("widget-") {
                Self.batches.withLock { $0.append(ids.components(separatedBy: ",")) }
                body = """
                {"Items":[{"Id":"widget-1","Type":"Movie","Name":"First","ProviderIds":{"Tmdb":"1"}},
                          {"Id":"widget-2","Type":"Movie","Name":"Replaced","ProviderIds":{"Tmdb":"92"}},
                          {"Id":"widget-3","Type":"Series","Name":"Wrong type"},
                          {"Id":"widget-8","Type":"Movie","Name":"Last","ImageTags":{"Primary":"cover"}}],
                 "TotalRecordCount":4}
                """
                break
            }
            body = #"{"Items":[{"Id":"fav","Type":"Series","Name":"Маяк","UserData":{"IsFavorite":true},"ProviderIds":{"Tmdb":"43"}}],"TotalRecordCount":1}"#
        case "/Users/viewer/Items/show":
            body = #"{"Id":"show","Type":"Series","Name":"Северное сияние","ProviderIds":{"Tmdb":"42"}}"#
        case "/Shows/show/Seasons":
            body = #"{"Items":[{"Id":"s1","Type":"Season","Name":"One","IndexNumber":1}]}"#
        case "/Shows/show/Episodes":
            body = #"{"Items":[{"Id":"e1","Type":"Episode","Name":"One","IndexNumber":1},{"Id":"e2","Type":"Episode","Name":"Two","IndexNumber":2}]}"#
        case "/api/v1/request":
            let first = url.query?.contains("skip=0") == true
            body = """
            {"pageInfo":{"pages":2,"pageSize":1,"results":2,"page":\(first ? 1 : 2)},
             "results":[{"id":\(first ? 1 : 2),"type":"tv","status":2,"requestedBy":{"id":\(first ? 8 : 7)},
             "seasons":[{"id":1,"seasonNumber":1}],"media":{"tmdbId":\(first ? 99 : 42),"mediaType":"tv"}}]}
            """
        case "/api/v1/tv/42", "/api/v1/tv/43", "/api/v1/tv/44":
            let id = url.lastPathComponent
            let title = id == "42" ? "Северное сияние" : id == "43" ? "Маяк" : "Созвездие"
            body = """
            {"id":\(id),"name":"\(title)","onUserWatchlist":\(id == "43"),
             "seasons":[{"id":1,"seasonNumber":1,"episodeCount":2},{"id":2,"seasonNumber":2,"airDate":"2099-03-14"}]}
            """
        case "/api/v1/watchlist", "/api/v1/watchlist/44":
            body = "{}"
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
