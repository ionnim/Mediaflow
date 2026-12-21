import Testing
import Foundation
@testable import Mediaflow

/// Home used to latch a config change into `needsReload` and consume it in `onAppear`. That works
/// when Settings is a tab (tvOS: leaving it re-appears Home), but on iOS Settings is a sheet over the
/// TabView, and a sheet dismiss fires no `onAppear` on the view underneath (measured on iOS 26), so
/// the flag stayed pending until the app was relaunched. Reloading is now scheduled directly and
/// coalesced, because Home Customize posts one notification per toggle.
@MainActor
struct HomeConfigReloadTests {
    final class MockLibraryService: JellyfinLibraryServiceProtocol, @unchecked Sendable {
        /// loadContent() always starts with getLibraries, so this counts reloads.
        var getLibrariesCalls = 0
        /// Held inside getLibraries, so a test can reschedule while a load is running.
        var librariesDelay: Duration = .zero

        /// Decoded on the MainActor by the test and handed over, because the model's Decodable
        /// conformance is actor-isolated and these protocol methods are not. nil makes getItems throw.
        var itemsResponse: JellyfinItemsResponse?
        var historyResponses: [ItemType: JellyfinItemsResponse]?
        var movieRecommendations: [[JellyfinItem]] = []

        struct Unused: Error {}

        /// Throws so loadContent skips reconciliation and leaves the test's rowConfigs alone.
        func getLibraries(userID: String) async throws -> [JellyfinLibrary] {
            getLibrariesCalls += 1
            if librariesDelay > .zero { try? await Task.sleep(for: librariesDelay) }
            throw Unused()
        }

        func getItems(userID: String, query: ItemQuery) async throws -> JellyfinItemsResponse {
            if let historyResponses, let type = query.includeItemTypes?.first {
                guard let response = historyResponses[type] else { throw Unused() }
                return response
            }
            guard let itemsResponse else { throw Unused() }
            return itemsResponse
        }
        func getResumeItems(userID: String, mediaType: String, limit: Int) async throws -> JellyfinItemsResponse {
            throw Unused()
        }
        func getNextUp(userID: String, seriesID: String?, limit: Int, rewatching: Bool) async throws -> JellyfinItemsResponse {
            throw Unused()
        }
        func getLatestMedia(userID: String, parentID: String?, includeItemTypes: [ItemType]?, limit: Int) async throws -> [JellyfinItem] {
            []
        }
        func getMovieRecommendations(userID: String, parentID: String?, limit: Int, fields: String) async throws -> [[JellyfinItem]] {
            movieRecommendations
        }
        func getGenres(userID: String) async throws -> [NamedItem] { [] }
    }

    private func makeViewModel(service: MockLibraryService) -> HomeViewModel {
        let vm = HomeViewModel(
            libraryService: service,
            imageService: JellyfinImageService(baseURLProvider: { nil }),
            userID: "u1",
            serverID: "s1"
        )
        // Keep the coalescing window short so these tests stay fast.
        vm.configReloadDebounce = .milliseconds(30)
        return vm
    }

    /// Long enough for the debounce window plus the (service-stubbed) load to finish.
    private func waitForReload() async {
        try? await Task.sleep(for: .milliseconds(400))
    }

    @Test func mobileReloadPlansOnlyEnabledShelvesAndSeparatesNextUp() {
        let serverID = "mobile-home-\(UUID().uuidString)"
        let vm = HomeViewModel(libraryService: MockLibraryService(), imageService: JellyfinImageService(baseURLProvider: { nil }),
                               userID: "u1", serverID: serverID, surface: .mobileHome)
        defer {
            UserDefaults.standard.removeObject(forKey: "homeMergeCWNextUp.\(vm.homeScope)")
            UserDefaults.standard.removeObject(forKey: "mobileHomeLayout.\(vm.homeScope)")
        }
        #expect(!vm.mergesNextUp)
        #expect(vm.plannedRows(from: vm.rowConfigs).map(\.type) == [.continueWatching, .nextUp, .recentlyAdded, .favorites, .topRatedShows])

        var layout = MobileHomeLayout()
        let options = layout.options(libraries: []).map { option in
            var changed = option
            if [.row(.nextUp), .row(.favorites), .row(.genres), .row(.upcoming)].contains(option.section) {
                changed.isEnabled = true
            }
            return changed
        }
        layout.update(options)
        layout.save(scope: vm.homeScope)
        HomeRowConfig.setMergeContinueWatchingNextUp(true, scope: vm.homeScope)
        vm.reloadConfig()
        #expect(vm.mergesNextUp)
        #expect(vm.plannedRows(from: [], mobileLibraries: []).map(\.type) == [.continueWatching, .recentlyAdded, .favorites, .topRatedShows, .genres])
        #expect(!vm.mobileHomeOptions.contains { $0.section == .row(.nextUp) })
        HomeRowConfig.setMergeContinueWatchingNextUp(false, scope: vm.homeScope)
        vm.reloadConfig()

        #expect(!vm.mergesNextUp)
        let planned = vm.plannedRows(from: vm.rowConfigs)
        #expect(planned.map(\.type) == [.continueWatching, .nextUp, .recentlyAdded, .favorites, .topRatedShows, .genres])
        #expect(planned.first(where: { $0.type == .genres })?.isTag == true)
    }

    @Test(arguments: [true, false])
    func sharedHomeLoadsPersonalShelvesOnlyWhenEnabled(enabled: Bool) async throws {
        let service = MockLibraryService()
        service.itemsResponse = try decodeResponse(
            #"{"Items":[{"Id":"watched","Name":"Watched","Type":"Movie","UserData":{"Played":true}}],"TotalRecordCount":1}"#
        )
        service.movieRecommendations = [try decodeResponse(
            #"{"Items":[{"Id":"recommended","Name":"Recommended","Type":"Movie"}],"TotalRecordCount":1}"#
        ).items]

        let vm = makeSharedHome(service: service, personalShelvesEnabled: enabled)
        await vm.loadContent()

        #expect(vm.recentlyWatched.map(\.id) == (enabled ? ["watched"] : []))
        #expect(vm.recommendedMovies?.map(\.id) == (enabled ? ["recommended"] : nil))
    }

    @Test func emptyRecommendationsDoNotMaskASharedHomeLoadFailure() async {
        let vm = makeSharedHome(service: MockLibraryService(), personalShelvesEnabled: true)
        await vm.loadContent()

        #expect(vm.recommendedMovies == [])
        #expect(vm.loadFailedEntirely)
    }

    @Test(arguments: [ItemType.episode, .series])
    func partialHistoryDoesNotEraseSeriesOnLiveRefresh(failure: ItemType) async throws {
        let service = MockLibraryService()
        let vm = makeSharedHome(service: service, personalShelvesEnabled: true)
        defer { UserDefaults.standard.removeObject(forKey: "mobileHomeLayout.\(vm.homeScope)") }
        service.historyResponses = [
            .movie: try decodeResponse(#"{"Items":[{"Id":"m","Name":"Film","Type":"Movie","UserData":{"Played":true,"LastPlayedDate":"2026-10-01T00:00:00Z"}}],"TotalRecordCount":1}"#),
            .episode: try decodeResponse(#"{"Items":[{"Id":"e","Name":"Episode","Type":"Episode","SeriesId":"s","UserData":{"Played":true,"LastPlayedDate":"2026-10-02T00:00:00Z"}}],"TotalRecordCount":1}"#),
            .series: try decodeResponse(#"{"Items":[{"Id":"s","Name":"Show","Type":"Series","UserData":{"Played":true}}],"TotalRecordCount":1}"#)
        ]
        let complete = await vm.loadRecentlyWatched(live: true)
        #expect(complete?.map(\.id) == ["s", "m"])
        service.historyResponses?[failure] = nil
        let liveRefresh = await vm.loadRecentlyWatched(live: true)
        #expect(liveRefresh == nil)
        let initialLoad = await vm.loadRecentlyWatched()
        #expect(initialLoad?.map(\.id) == ["m"])
    }

    @Test func carouselKeepsOnlyMoviesFromTheOldDiskCacheAndTheServer() async throws {
        let identity = CacheIdentity(serverID: "hero-cache-\(UUID().uuidString)", userID: "u1")
        let selection = HomeViewModel.HeroSelection(mode: .default, excludedLibraries: [], mobile: true)
        let response = try decodeResponse(#"""
        {"Items":[
            {"Id":"s","Name":"Series","Type":"Series","BackdropImageTags":["show"]},
            {"Id":"m","Name":"Movie","Type":"Movie","BackdropImageTags":["film"]}
        ],"TotalRecordCount":2}
        """#)
        let cache = FilterCache.shared
        cache.setHomeFilterItems(response.items, filterKey: selection.cacheKey, identity: identity)
        cache.flush()
        defer { cache.evict(identity: identity) }

        let service = MockLibraryService()
        service.itemsResponse = response
        let vm = HomeViewModel(libraryService: service, imageService: JellyfinImageService(baseURLProvider: { nil }),
                               userID: identity.userID, serverID: identity.serverID, surface: .mobileHome)
        #expect(vm.heroItems.map(\.id) == ["m"])
        #expect(vm.heroLoaded == nil)

        await vm.loadHero(vm.currentHeroSelection)
        #expect(vm.heroItems.map(\.id) == ["m"])
        #expect(cache.homeFilterItems(filterKey: selection.cacheKey, identity: identity)?.map(\.id) == ["m"])
    }

    #if os(tvOS)
    @Test func jellyfinPreviewRequiresAnHLSPlaylistWithoutASelectedSubtitle() throws {
        func allowed(_ path: String) throws -> Bool {
            HomeHeroTrailerStream.allowsPreviewPlaylist(try #require(URL(string: path)))
        }
        #expect(try allowed("/Videos/1/master.m3u8?AudioStreamIndex=1&SubtitleMethod=Encode"))
        #expect(try allowed("/master.m3u8?SubtitleStreamIndex=-1&SubtitleMethod=Encode"))
        #expect(try allowed("/master.m3u8"))
        #expect(try !allowed("/master.m3u8?subtitlestreamindex=0&subtitlemethod=encode"))
        #expect(try !allowed("/master.m3u8?SubtitleStreamIndex=2"))
        #expect(try !allowed("/master.m3u8?SubtitleStreamIndex=-1&SubtitleStreamIndex=1"))
        #expect(try !allowed("/master.m3u8?SubtitleStreamIndex=invalid"))
        #expect(try !allowed("/stream.mkv"))
    }

    @Test func televisionUsesServerSearchWithoutWritingProfileChoices() {
        let suite = "tvSearch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = AssistantModelStore(directory: directory, defaults: defaults, configuration: .ephemeral, files: [:])
        #expect(store.allowsServerQuery(for: ProfileKey(serverID: "a", userID: "one")))
        #expect(store.allowsServerQuery(for: ProfileKey(serverID: "b", userID: "two")))
        #expect(defaults.object(forKey: "assistant.serverQuery.profiles") == nil)
    }

    @Test func highlightsKeepGridOrderAndLoopOnlyThroughTheFirstEight() {
        let grid = (1...11).map(String.init)
        var pages = TVPosterPages(items: TVBrowseHighlights.firstPage(grid), selected: nil, key: \.self)
        #expect(pages.items == Array(grid[0..<8]))
        pages.move(by: -1)
        #expect(pages.current == "8")
        pages.move(by: 1)
        #expect(pages.current == "1")
        #expect(TVBrowseHighlights.firstPage(["B", "A"]) == ["B", "A"])
        #expect(TVBrowseHighlights.firstPage([String]()).isEmpty)
    }

    @Test func failedTrailerNeverMasksTheNextPlayableVariant() throws {
        let response = try decodeResponse(#"""
        {"Items":[{"Id":"x","Name":"Missing","Type":"Trailer","LocationType":"Virtual"},
                  {"Id":"1","Name":"Invalid","Type":"Trailer"},{"Id":"1","Name":"Duplicate","Type":"Trailer"},
                  {"Id":"2","Name":"Ready","Type":"Trailer"}],"TotalRecordCount":4}
        """#)
        let items = response.items
        #expect(HomeHeroTrailerStream.candidates(items, excluding: []).map(\.id) == ["1", "2"])
        #expect(HomeHeroTrailerStream.candidates(items, excluding: ["1"]).map(\.id) == ["2"])
        #expect(HomeHeroTrailerStream.candidates(items, excluding: ["1", "2"]).isEmpty)
    }

    @Test func recommendationsPreserveTappedTitleIfTheShelfRotates() throws {
        let response = try decodeResponse(#"""
        {"Items":[{"Id":"1","Name":"One","Type":"Movie"},{"Id":"2","Name":"Two","Type":"Movie"},
                  {"Id":"3","Name":"Three","Type":"Movie"}],"TotalRecordCount":3}
        """#)
        let items = response.items
        var pages = TVRecommendationPages(items: items, selected: items[1])
        #expect(pages.pageNumber == 2)
        pages.refresh([items[0], items[2]])
        #expect(pages.current?.id == "2")
        #expect(pages.items.map(\.id) == ["1", "2", "3"])
        pages.refresh([])
        #expect(pages.current?.id == "2")
        #expect(pages.slots.count == 1)
    }

    @Test func televisionRecommendationProgressSurvivesLoadingAndStaysWithItsViewer() throws {
        let profile = ProfileKey(serverID: "a", userID: "alice")
        let response = try decodeResponse(#"""
        {"Items":[{"Id":"m","Name":"Title","Type":"Movie","RunTimeTicks":10000000000},
                  {"Id":"n","Name":"Later","Type":"Movie","RunTimeTicks":10000000000}],"TotalRecordCount":2}
        """#)
        let original = response.items[0]
        let otherCopy = original.stamped(serverID: "b")
        var pages = TVRecommendationPages(items: [original, otherCopy])
        func stop(_ ticks: Int64, server: String? = "b", user: String? = "bob",
                  itemID: String = "m", loading: Bool = true) {
            var info: [String: Any] = [PlaybackProgressKey.itemID: itemID, PlaybackProgressKey.positionTicks: ticks]
            info[PlaybackProgressKey.serverID] = server
            info[PlaybackProgressKey.userID] = user
            let note = Notification(name: .playbackProgressDidChange, object: nil, userInfo: info)
            pages.applyPlaybackPosition(note, profile: profile, loading: loading) { serverID in
                switch serverID {
                case "a": "alice"
                case "b": "bob"
                default: nil
                }
            }
        }

        stop(1_000_000_000)
        stop(2_000_000_000)
        stop(3_000_000_000, user: "formerViewer")
        stop(4_000_000_000, server: "a")
        stop(5_000_000_000, itemID: "n")
        #expect(pages.current?.userData?.playbackPositionTicks == nil)
        #expect(pages.movie(at: 1)?.userData?.playbackPositionTicks == 2_000_000_000)

        pages.refresh([otherCopy, response.items[1].stamped(serverID: "b"), original], primaryServerID: "a")
        #expect(pages.current?.userData?.playbackPositionTicks == nil)
        #expect(pages.movie(at: 0)?.userData?.playbackPositionTicks == 2_000_000_000)
        #expect(pages.movie(at: 1)?.userData?.playbackPositionTicks == 5_000_000_000)
        stop(10_000_000_000, loading: false)
        #expect(pages.movie(at: 0)?.userData?.played == true)
        #expect(pages.movie(at: 0)?.userData?.playbackPositionTicks == 0)
        stop(6_000_000_000, server: nil, user: nil, loading: false)
        #expect(pages.current?.userData?.playbackPositionTicks == 6_000_000_000)
    }

    @Test func televisionRecommendationsRefreshTheSelectedServerCopyWithCredits() throws {
        let fields = Set(TVRecommendedMoviesPage.fields.components(separatedBy: ","))
        #expect(fields.isSuperset(of: ["Overview", "Genres", "People", "Tags", "LocalTrailerCount"]))
        let sparse = try decodeResponse(#"{"Items":[{"Id":"m","Name":"Title","Type":"Movie"}],"TotalRecordCount":1}"#)
        let item = try #require(sparse.items.first)
        let primary = item.stamped(serverID: "a")
        var pages = TVRecommendationPages(items: [primary, item.stamped(serverID: "b")])
        pages.move(by: 1)
        let updated = try decodeResponse(#"""
        {"Items":[{"Id":"m","Name":"Title","Type":"Movie","Genres":["Drama"],"Overview":"Film synopsis",
                   "People":[{"Id":"p","Type":"Actor","Name":"Someone"}]}],"TotalRecordCount":1}
        """#)
        let movie = try #require(updated.items.first)
        pages.refresh([movie.stamped(serverID: "b"), primary])
        #expect(pages.current?.serverID == "b")
        #expect(pages.current?.overview == "Film synopsis")
        #expect(pages.current?.people?.first?.name == "Someone")
        #expect(pages.position == 0)
    }

    @Test func televisionRecommendationsPageInBothDirectionsWithOnlyTwoNeighbours() throws {
        let response = try decodeResponse(#"""
        {"Items":[{"Id":"1","Name":"One","Type":"Movie"},{"Id":"2","Name":"Two","Type":"Movie"},
                  {"Id":"3","Name":"Three","Type":"Movie"}],"TotalRecordCount":3}
        """#)
        var pages = TVRecommendationPages(items: [])
        #expect(pages.current == nil)
        #expect(pages.pageNumber == 0)
        pages.refresh(Array(response.items.prefix(1)))
        pages.move(by: -1)
        #expect(pages.slots.count == 1)
        #expect(pages.position == 0)

        pages.refresh(response.items)
        #expect(pages.slots.compactMap { pages.movie(at: $0)?.id } == ["3", "1", "2"])
        pages.move(by: -1)
        #expect(pages.current?.id == "3")
        #expect(pages.pageNumber == 3)
        pages.move(by: 1)
        #expect(pages.current?.id == "1")
        #expect(pages.pageNumber == 1)
        for _ in 0..<4 { pages.move(by: 1) }
        #expect(pages.current?.id == "2")
        pages.refresh([response.items[0], response.items[2]])
        #expect(pages.slots.compactMap { pages.movie(at: $0)?.id } == ["3", "1", "3"])
        pages.refresh([])
        #expect(pages.current == nil)
    }

    @Test func televisionHomePreservesCarouselOff() {
        let vm = makeSharedHome(service: MockLibraryService(), personalShelvesEnabled: true)
        HomeHeroMode.setStored(.off, scope: vm.homeScope)
        #expect(vm.currentHeroSelection.mode == .off)
        #expect(vm.currentHeroSelection.mobile)
    }
    #endif

    private func makeSharedHome(service: MockLibraryService, personalShelvesEnabled: Bool) -> HomeViewModel {
        let serverID = "shared-home-\(UUID().uuidString)"
        let scope = ProfileKey(serverID: serverID, userID: "u1").storageScope
        var layout = MobileHomeLayout()
        let options = layout.options(libraries: []).map { option in
            var updated = option
            updated.isEnabled = personalShelvesEnabled && [.recentlyWatched, .recommendedMovies].contains(option.section)
            return updated
        }
        layout.update(options)
        layout.save(scope: scope)

        return HomeViewModel(libraryService: service, imageService: JellyfinImageService(baseURLProvider: { nil }),
                             userID: "u1", serverID: serverID, surface: .mobileHome)
    }

    @Test func configChangeTriggersAReloadWithoutAnyOnAppear() async {
        let service = MockLibraryService()
        let vm = makeViewModel(service: service)

        vm.scheduleConfigReload()
        await waitForReload()

        #expect(service.getLibrariesCalls == 1)
    }

    /// Home Customize posts one notification per toggle; flipping several rows must not fan out one
    /// full home reload per toggle.
    @Test func burstOfConfigChangesCoalescesIntoOneReload() async {
        let service = MockLibraryService()
        let vm = makeViewModel(service: service)

        for _ in 0..<5 {
            vm.scheduleConfigReload()
        }
        await waitForReload()

        #expect(service.getLibrariesCalls == 1)
    }

    /// A change arriving after the previous reload already ran must schedule a fresh one, not be
    /// swallowed as a duplicate.
    @Test func laterConfigChangeSchedulesAnotherReload() async {
        let service = MockLibraryService()
        let vm = makeViewModel(service: service)

        vm.scheduleConfigReload()
        await waitForReload()
        vm.scheduleConfigReload()
        await waitForReload()

        #expect(service.getLibrariesCalls == 2)
    }

    /// BRW-207: the offline progress sync posts one notification per item; Home must answer a burst
    /// with one load.
    @Test func burstOfProgressNotificationsCoalescesIntoOneReload() async {
        let service = MockLibraryService()
        let vm = makeViewModel(service: service)

        for index in 0..<5 {
            vm.scheduleReload(applying: ("item-\(index)", Int64(index)))
        }
        await waitForReload()

        #expect(service.getLibrariesCalls == 1)
    }

    /// R-BROWSE-7: the positions handed to scheduleReload are on screen after the load (issue #24).
    @Test func positionsAreReappliedAfterTheDebouncedReload() async throws {
        let service = MockLibraryService()
        let vm = try await viewModelShowingOneFavoriteEpisode(service: service)
        vm.scheduleReload(applying: ("e1", 12_345))
        await waitForReload()
        let item = try #require(vm.rows.first { $0.type == .favoriteEpisodes }?.items.first)
        #expect(item.userData?.playbackPositionTicks == 12_345)
    }

    /// R-BROWSE-3: a request that lands while a scheduled load runs waits for it instead of cancelling it.
    @Test func aReloadAskedDuringARunningLoadFollowsIt() async {
        let service = MockLibraryService()
        service.librariesDelay = .milliseconds(300)
        let vm = makeViewModel(service: service)
        vm.scheduleReload()
        try? await Task.sleep(for: .milliseconds(150))
        #expect(service.getLibrariesCalls == 1)
        vm.scheduleReload()
        try? await Task.sleep(for: .milliseconds(1200))
        #expect(service.getLibrariesCalls == 2)
    }

    /// R-BROWSE-3: Home hidden when the debounce fires means no load, only a dirty mark.
    @Test func aHiddenHomeDoesNotReloadWhenTheDebounceFires() async {
        let service = MockLibraryService()
        let vm = makeViewModel(service: service)
        vm.isHidden = true
        vm.scheduleReload()
        await waitForReload()
        #expect(service.getLibrariesCalls == 0)
    }

    /// FR-BRW-4: a position queued for a skipped reload gives way to a newer one for the same item.
    @Test func aSkippedReloadKeepsTheNewestPositionPerItem() async {
        let vm = makeViewModel(service: MockLibraryService())
        vm.isHidden = true
        vm.scheduleReload(applying: ("a", 100))
        await waitForReload()
        #expect(vm.pendingPositions[.init(serverID: vm.serverID, itemID: "a")] == 100)
        vm.applyPlaybackPosition(itemID: "a", ticks: 400)
        #expect(vm.pendingPositions[.init(serverID: vm.serverID, itemID: "a")] == 400)
    }

    private func decodeResponse(_ json: String) throws -> JellyfinItemsResponse {
        try JSONDecoder().decode(JellyfinItemsResponse.self, from: Data(json.utf8))
    }

    private func viewModelShowingOneFavoriteEpisode(
        service: MockLibraryService
    ) async throws -> HomeViewModel {
        service.itemsResponse = try decodeResponse(
            #"{"Items":[{"Id":"e1","Name":"E1","Type":"Episode"}],"TotalRecordCount":1}"#)
        let vm = makeViewModel(service: service)
        vm.rowConfigs = [HomeRowConfig(type: .favoriteEpisodes, isEnabled: true, sortOrder: 0)]
        await vm.loadContent()
        #expect(vm.rows.contains { $0.type == .favoriteEpisodes })
        return vm
    }

    /// Unfavoriting the last episode: the server correctly returns zero items (verified on device),
    /// but the row kept its previous items because a successful-but-empty result hit the same
    /// `case .empty: break` as a failed fetch, so the stale card stayed until the app was relaunched.
    @Test func rowThatBecameEmptyIsRemoved() async throws {
        let service = MockLibraryService()
        let vm = try await viewModelShowingOneFavoriteEpisode(service: service)

        service.itemsResponse = try decodeResponse(#"{"Items":[],"TotalRecordCount":0}"#)
        await vm.loadContent()

        #expect(!vm.rows.contains { $0.type == .favoriteEpisodes })
    }

    /// The other half of the contract: a failed refresh must NOT wipe on-screen rows, so a transient
    /// CDN hiccup doesn't blank Home. This is why "empty" and "failed" have to stay distinguishable.
    @Test func rowSurvivesAFailedRefresh() async throws {
        let service = MockLibraryService()
        let vm = try await viewModelShowingOneFavoriteEpisode(service: service)

        service.itemsResponse = nil
        await vm.loadContent()

        #expect(vm.rows.contains { $0.type == .favoriteEpisodes })
        #expect(vm.rows.first { $0.type == .favoriteEpisodes }?.items.count == 1)
    }
}
