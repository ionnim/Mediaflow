import Foundation
import Testing
@testable import Mediaflow

@MainActor
struct WatchlistTests {
    #if os(iOS) || os(tvOS)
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
