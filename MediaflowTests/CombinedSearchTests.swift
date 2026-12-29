import Foundation
import Testing
@testable import Mediaflow

@MainActor
struct CombinedSearchTests {
    @Test func horizontalSwipesSwitchSearchTabsWithoutTakingVerticalScroll() {
        #expect(SearchResultsTab.library.swiping(horizontal: -84, vertical: 15, rightToLeft: false) == .requests)
        #expect(SearchResultsTab.requests.swiping(horizontal: 96, vertical: -10, rightToLeft: false) == .library)
        #expect(SearchResultsTab.library.swiping(horizontal: -80, vertical: 140, rightToLeft: false) == .library)
        #expect(SearchResultsTab.requests.swiping(horizontal: 13, vertical: 2, rightToLeft: false) == .requests)
        #expect(SearchResultsTab.requests.swiping(horizontal: -80, vertical: 0, rightToLeft: false) == .requests)
        #expect(SearchResultsTab.library.swiping(horizontal: 80, vertical: 0, rightToLeft: true) == .requests)
    }

    final class FakeItems: JellyfinItemServiceProtocol, @unchecked Sendable {
        var items: [JellyfinItem] = []
        var delay: Duration = .zero
        var fail = false
        func getCollectionItems(userID: String, query: ItemQuery) async throws -> JellyfinItemsResponse {
            if delay > .zero { try? await Task.sleep(for: delay) }
            if fail { throw URLError(.cannotConnectToHost) }
            return JellyfinItemsResponse(items: items, totalRecordCount: items.count)
        }
        struct NotUsed: Error {}
        func getItemDetail(userID: String, itemID: String) async throws -> JellyfinItem { throw NotUsed() }
        func getLocalTrailers(userID: String, itemID: String) async throws -> [JellyfinItem] { [] }
        func getSpecialFeatures(userID: String, itemID: String) async throws -> [JellyfinItem] { [] }
        func getSeasons(seriesID: String, userID: String) async throws -> JellyfinItemsResponse { throw NotUsed() }
        func getEpisodes(seriesID: String, seasonID: String, userID: String) async throws -> JellyfinItemsResponse { throw NotUsed() }
        func getSimilarItems(itemID: String, userID: String, limit: Int) async throws -> JellyfinItemsResponse { throw NotUsed() }
        func getPlaylistItems(playlistID: String, userID: String, startIndex: Int, limit: Int) async throws -> JellyfinItemsResponse { throw NotUsed() }
        func setFavorite(userID: String, itemID: String, isFavorite: Bool) async throws {}
        func setPlayed(userID: String, itemID: String, isPlayed: Bool) async throws {}
        func setRating(userID: String, itemID: String, rating: Double?) async throws {}
        func clearPlaybackPosition(userID: String, itemID: String) async throws {}
        func findByTmdbID(userID: String, tmdbID: Int, searchTerm: String?) async throws -> JellyfinItem? { nil }
        func findByProviderIDs(
            userID: String, tmdbID: Int?, tvdbID: Int?, imdbID: String?, includeItemTypes: [ItemType], searchTerm: String?
        ) async throws -> JellyfinItem? { nil }
        func searchPersons(userID: String, name: String, limit: Int) async throws -> [JellyfinItem] { [] }
        func deleteItem(itemID: String) async throws {}
    }

    private func item(_ id: String, server: String, sort: String, tmdb: String? = nil) throws -> JellyfinItem {
        let ids = tmdb.map { #","ProviderIds":{"Tmdb":"\#($0)"}"# } ?? ""
        return try JSONDecoder().decode(JellyfinItem.self, from: Data(
            #"{"Id":"\#(id)","Name":"\#(sort)","SortName":"\#(sort)","Type":"Movie","ServerId":"\#(server)"\#(ids)}"#.utf8))
    }

    private func model(_ a: FakeItems, _ b: FakeItems) -> SearchViewModel {
        let vm = SearchViewModel(
            itemService: a, seerrSearchService: nil, userID: "u-a",
            sources: [SearchSource(serverID: "a", userID: "u-a", itemService: a, isActive: true),
                      SearchSource(serverID: "b", userID: "u-b", itemService: b, isActive: false)])
        vm.secondaryDeadline = .milliseconds(300)
        return vm
    }

    private func search(_ vm: SearchViewModel, _ text: String) async {
        vm.query = text
        vm.scheduleSearch()
        try? await Task.sleep(for: .milliseconds(1200))
    }

    @Test func pastedTitleBypassesRemoteSearchAndCannotStartPlayback() throws {
        let vm = model(FakeItems(), FakeItems())
        var opened = [SharedTitleLink]()
        vm.openSharedTitle = { opened.append($0) }
        vm.query = " mediaflow://share/v1/movie?tmdb=42&t=20 "
        vm.scheduleSearch()
        #expect(vm.query.isEmpty && !vm.isSearching)
        #expect(opened.count == 1 && opened.first?.seconds == 20)
        vm.query = "mediaflow://play/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
        vm.scheduleSearch()
        #expect(opened.count == 1 && !vm.isSearching && vm.errorMessage != nil)
    }

    @Test func emptyParticipantsWhileRestoringTheProfileCanRecover() async throws {
        let library = FakeItems()
        library.items = [try item("1", server: "a", sort: "Alpha")]
        let vm = SearchViewModel(itemService: library, seerrSearchService: nil, userID: "u", sources: [])
        await search(vm, "Alpha")
        #expect(vm.jellyfinResults.isEmpty)
        #expect(vm.errorMessage != nil)
        #expect(!vm.isSearching)

        vm.sources = [SearchSource(serverID: "a", userID: "u", itemService: library, isActive: true)]
        await search(vm, "Alpha")
        #expect(vm.jellyfinResults.map(\.id) == ["1"])
        #expect(vm.errorMessage == nil)
    }

    @Test func aWholeBrandMovesOnlyItsOwnSectionAboveTheGrid() throws {
        let disney = SearchSections(query: "  DISNEY ")
        #expect(disney.order == [.studios, .titles, .services])
        #expect(disney.studios.first?.name == "Disney")
        #expect(disney.services.first?.name == "Disney+")
        let streaming = SearchSections(query: "Disney Plus")
        #expect(streaming.order == [.services, .titles])
        #expect(streaming.services.map(\.name) == ["Disney+"])
        #expect(SearchSections(query: "нетфликс").order == [.services, .titles])
        #expect(SearchSections(query: "disn").order == [.titles, .studios, .services])
        #expect(SearchSections(query: "Pixar").order == [.studios, .titles])
        #expect(SearchSections(query: "warner bros").studios.first?.id == 174)
        #expect(SearchSections(query: "  ").order == [.titles])
    }

    @Test func exactPersonAliasWinsAndDirectoryRefreshDoesNotDuplicateTheRow() throws {
        let actor = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            #"{"Id":"ru","Name":"Крис Эванс","OriginalTitle":"Chris Evans","Type":"Person"}"#.utf8))
        let exact = PersonSearchHit(people: [LibraryPerson(actor)], russian: true)
        let other = PersonSearchHit(people: [LibraryPerson(JellyfinItem(id: "other", name: "Chris Evans Jr.",
                                                                        type: .person))], russian: false)
        var matches = SearchSections(query: "Chris Evans")
        matches.setPeople([other], query: "Chris Evans")
        #expect(matches.order == [.titles, .people])
        matches.setPeople([other, exact], query: " chris  EVANS ")
        #expect(matches.order == [.people, .titles])
        #expect(matches.people.map(\.id) == [exact.id, other.id])
        matches.setPeople([], query: "Chris Evans")
        #expect(matches.order == [.titles])
    }

    @Test func providerOnlyResultsSurviveEmptyTitleSearchAndClearWithTheQuery() async throws {
        let vm = SearchViewModel(itemService: FakeItems(), seerrSearchService: nil, userID: "u")
        await search(vm, "Netflix")
        #expect(vm.jellyfinResults.isEmpty && vm.sections.hasOtherResults)
        #expect(vm.sections.order == [.services, .titles])
        let netflix = try #require(vm.sections.services.first)
        #expect(netflix.logoPath == CatalogProviders.networks.first(where: { $0.name == "Netflix" })?.logoPath)
        #if os(iOS)
        #expect(netflix.catalogFilter(isStudio: false) == .tvNetwork(id: 213, name: "Netflix"))
        #else
        #expect(netflix.catalogFilter(isStudio: false).hasMixedMedia)
        #endif
        vm.query = "n"
        vm.scheduleSearch()
        #expect(!vm.sections.hasOtherResults)
        #expect(vm.sections.services.isEmpty)
    }

    @Test func resultsFromBothServersMergeBySortName() async throws {
        let a = FakeItems(); a.items = [try item("a1", server: "a", sort: "Zulu")]
        let b = FakeItems(); b.items = [try item("b1", server: "b", sort: "Alpha")]
        let vm = model(a, b)
        await search(vm, "xx")
        #expect(vm.jellyfinResults.map(\.id) == ["b1", "a1"])
    }

    @Test func theSameTitleOnBothServersAppearsOnce() async throws {
        let a = FakeItems(); a.items = [try item("a1", server: "a", sort: "Heat", tmdb: "949")]
        let b = FakeItems(); b.items = [try item("b1", server: "b", sort: "Heat", tmdb: "949")]
        let vm = model(a, b)
        await search(vm, "heat")
        #expect(vm.jellyfinResults.map(\.originKey) == ["a|a1"])
    }

    @Test func slowSecondaryDoesNotHoldSearch() async throws {
        let a = FakeItems(); a.items = [try item("a1", server: "a", sort: "Heat")]
        let b = FakeItems(); b.delay = .seconds(5)
        let vm = model(a, b)
        let clock = ContinuousClock()
        let start = clock.now
        await search(vm, "heat")
        #expect(vm.jellyfinResults.map(\.id) == ["a1"])
        #expect(clock.now - start < .seconds(3))
        #expect(vm.errorMessage == nil)
    }

    @Test func failingSecondaryIsSilentButFailingActiveStillReports() async throws {
        let a = FakeItems(); a.fail = true
        let b = FakeItems(); b.items = [try item("b1", server: "b", sort: "Heat")]
        let vm = model(a, b)
        await search(vm, "heat")
        #expect(vm.jellyfinResults.map(\.id) == ["b1"])
        #expect(vm.errorMessage == nil)
    }

    @Test func oneSourceIsTodaysPath() async throws {
        let a = FakeItems(); a.items = [try item("a1", server: "a", sort: "Heat")]
        let vm = SearchViewModel(itemService: a, seerrSearchService: nil, userID: "u-a")
        await search(vm, "heat")
        #expect(vm.jellyfinResults.map(\.id) == ["a1"])
        #expect(vm.sources.count == 1)
    }

    private struct WaitingCatalog: SeerrSearchServiceProtocol {
        let release: AsyncStream<Void>

        func search(query: String, page: Int) async throws -> SeerrSearchResults {
            for await _ in release { break }
            return SeerrSearchResults(media: [.stub(tmdbID: 949, mediaType: .movie),
                                              .stub(tmdbID: 17, mediaType: .movie)])
        }
    }

    @Test func libraryIsVisibleBeforeCatalogAndLateResultsStillDedupe() async throws {
        let a = FakeItems()
        a.items = [try item("a1", server: "a", sort: "Heat", tmdb: "949")]
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let vm = SearchViewModel(itemService: a, seerrSearchService: WaitingCatalog(release: gate.stream), userID: "u")
        vm.seerrResults = [.stub(tmdbID: 11, mediaType: .movie)]
        vm.query = "Heat"
        vm.scheduleSearch()
        let deadline = ContinuousClock.now + .seconds(3)
        while vm.isSearching, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!vm.isSearching)
        #expect(vm.jellyfinResults.map(\.id) == ["a1"])
        #expect(vm.seerrResults.isEmpty)
        vm.selectedResultsTab = .requests
        #expect(vm.isSearching)
        gate.continuation.yield(())
        let catalogDeadline = ContinuousClock.now + .seconds(2)
        while vm.seerrResults.isEmpty, ContinuousClock.now < catalogDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(vm.seerrResults.map(\.stableKey) == [SeerrMedia.stub(tmdbID: 17, mediaType: .movie).stableKey])
        #expect(!vm.isSearching)
    }

    @Test func requestsKeepPendingAndProcessingTitlesButExcludeLibraryMatches() throws {
        let owned = try item("owned", server: "a", sort: "Heat", tmdb: "949")
        let fulfilled = SeerrMedia.stub(tmdbID: 2, mediaType: .tv, mediaInfo: info(.available))
        let partial = SeerrMedia.stub(tmdbID: 3, mediaType: .tv, mediaInfo: info(.partiallyAvailable))
        let pending = SeerrMedia.stub(tmdbID: 4, mediaType: .movie, mediaInfo: info(.pending))
        let processing = SeerrMedia.stub(tmdbID: 5, mediaType: .movie, mediaInfo: info(.processing))
        let newMovie = SeerrMedia.stub(tmdbID: 6, mediaType: .movie)
        let deletedShow = SeerrMedia.stub(tmdbID: 949, mediaType: .tv, mediaInfo: info(.deleted))
        let catalog = [SeerrMedia.stub(tmdbID: 949, mediaType: .movie), fulfilled, partial,
                       pending, processing, newMovie, deletedShow]

        let requests = SearchViewModel.requestableResults(catalog, matching: [owned])
        #expect(requests.map(\.stableKey) == [pending.stableKey, processing.stableKey, newMovie.stableKey, deletedShow.stableKey])
        #expect(requests.compactMap { $0.mediaInfo?.displayStatus } == [.pending, .processing, .deleted])
        #expect(!SeerrRequestDraft.isWorthRequesting(.pending))
        #expect(!SeerrRequestDraft.isWorthRequesting(.processing))
    }

    private struct RequestedMovieCatalog: SeerrSearchServiceProtocol {
        let movie: SeerrMedia

        func search(query: String, page: Int) async throws -> SeerrSearchResults {
            SeerrSearchResults(media: query == movie.displayTitle && page == 1 ? [movie] : [])
        }
    }

    @Test func requestedMovieMovesFromRequestsToLibraryWhenJellyfinCatchesUp() async throws {
        let library = FakeItems()
        let movie = SeerrMedia.stub(tmdbID: 949, mediaType: .movie, title: "Heat", mediaInfo: info(.processing))
        let vm = SearchViewModel(itemService: library, seerrSearchService: RequestedMovieCatalog(movie: movie), userID: "u")
        vm.query = movie.displayTitle
        vm.scheduleSearch()
        let deadline = ContinuousClock.now + .seconds(3)
        while vm.isSearching, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(vm.jellyfinResults.isEmpty)
        #expect(vm.seerrResults.map(\.stableKey) == [movie.stableKey])
        #expect(vm.resultsTab(hasLibrary: !vm.jellyfinResults.isEmpty, hasRequests: !vm.seerrResults.isEmpty,
                              offersRequests: true) == .requests)

        // Jellyfin has the file now, but Seerr's next search still reports processing.
        library.items = [try item("local", server: "a", sort: "Heat", tmdb: "949")]
        // Wait for both responses. The library tab can finish before the catalog arrives.
        vm.selectedResultsTab = .requests
        vm.scheduleSearch()
        let libraryDeadline = ContinuousClock.now + .seconds(3)
        while vm.isSearching, ContinuousClock.now < libraryDeadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!vm.isSearching)
        #expect(vm.jellyfinResults.map(\.id) == ["local"])
        #expect(vm.seerrResults.isEmpty)
        vm.selectedResultsTab = nil
        #expect(vm.resultsTab(hasLibrary: !vm.jellyfinResults.isEmpty, hasRequests: !vm.seerrResults.isEmpty,
                              offersRequests: true) == .library)
    }

    @Test func resultsPreferTheLibraryAndRespectTheSelectedTab() {
        let vm = SearchViewModel(itemService: FakeItems(), seerrSearchService: nil, userID: "u-a")
        #expect(vm.resultsTab(hasLibrary: true, hasRequests: true, offersRequests: true) == .library)
        #expect(vm.resultsTab(hasLibrary: false, hasRequests: true, offersRequests: true) == .requests)

        vm.selectedResultsTab = .requests
        #expect(vm.resultsTab(hasLibrary: true, hasRequests: false, offersRequests: true) == .requests)
        #expect(vm.resultsTab(hasLibrary: false, hasRequests: true, offersRequests: false) == .library)

        vm.query = " "
        vm.scheduleSearch()
        #expect(vm.selectedResultsTab == nil)
    }

    private func info(_ status: SeerrMediaStatus) -> SeerrMediaInfo {
        SeerrMediaInfo(id: nil, tmdbId: nil, status: status, requests: nil, seasons: nil, jellyfinMediaId: nil)
    }
}
