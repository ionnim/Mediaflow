import Testing
import Foundation
@testable import Mediaflow

/// Audit 2026-11-17 CAT-206 and CAT-207: the admin approval queue.
@MainActor
struct CatalogAdminQueueTests {
    private struct Boom: Error {}

    @MainActor private final class Discover: SeerrDiscoverServiceProtocol {
        var calls = 0
        var active = 0
        var maxActive = 0
        var items: [SeerrMedia] = []
        var failedMovieProvider: Int?
        var failAllProviders = false
        var delay = Duration.zero

        private func resolve(fail: Bool = false) async throws -> SeerrDiscoverResult {
            calls += 1
            active += 1
            maxActive = max(active, maxActive)
            defer { active -= 1 }
            if delay > .zero { try await Task.sleep(for: delay) }
            await Task.yield()
            if fail || failAllProviders { throw Boom() }
            return SeerrDiscoverResult(page: 1, totalPages: 1, totalResults: items.count, results: items)
        }
        func trending(page: Int) async throws -> SeerrDiscoverResult { throw Boom() }
        func popularMovies(page: Int) async throws -> SeerrDiscoverResult { throw Boom() }
        func popularTV(page: Int) async throws -> SeerrDiscoverResult { throw Boom() }
        func upcomingMovies(page: Int, language: String?) async throws -> SeerrDiscoverResult { throw Boom() }
        func upcomingTV(page: Int) async throws -> SeerrDiscoverResult { throw Boom() }
        func moviesByGenre(genreID: Int, page: Int) async throws -> SeerrDiscoverResult { throw Boom() }
        func tvByGenre(genreID: Int, page: Int) async throws -> SeerrDiscoverResult { throw Boom() }
        func moviesByStudio(studioID: Int, page: Int) async throws -> SeerrDiscoverResult { try await resolve() }
        func tvByNetwork(networkID: Int, page: Int) async throws -> SeerrDiscoverResult { try await resolve() }
        func moviesByWatchProvider(providerID: Int, region: String, page: Int) async throws -> SeerrDiscoverResult {
            try await resolve(fail: providerID == failedMovieProvider)
        }
        func tvByWatchProvider(providerID: Int, region: String, page: Int) async throws -> SeerrDiscoverResult { try await resolve() }
        func movieGenres() async throws -> [SeerrGenreSlide] { throw Boom() }
        func tvGenres() async throws -> [SeerrGenreSlide] { throw Boom() }
        func browse(_ section: CatalogBrowseSection, page: Int) async throws -> SeerrDiscoverResult { throw Boom() }
        func sortedPage(source: SeerrCatalogSource, sort: LibrarySort, page: Int) async throws -> SeerrDiscoverResult { throw Boom() }
        func watchlist(page: Int) async throws -> SeerrWatchlistPage { throw Boom() }
        func setWatchlisted(_ media: SeerrMedia, saved: Bool) async throws { throw Boom() }
    }

    private final class Media: SeerrMediaServiceProtocol, @unchecked Sendable {
        func movieDetail(tmdbID: Int) async throws -> SeerrMovieDetail { throw Boom() }
        func tvDetail(tmdbID: Int) async throws -> SeerrTVDetail { throw Boom() }
        func tvSeasonDetail(tmdbID: Int, seasonNumber: Int) async throws -> SeerrSeasonDetail { throw Boom() }
        func collection(collectionID: Int) async throws -> SeerrCollection { throw Boom() }
        func recommendations(mediaType: SeerrMediaType, tmdbID: Int) async throws -> [SeerrMedia] { [] }
        func similar(mediaType: SeerrMediaType, tmdbID: Int) async throws -> [SeerrMedia] { [] }
        func ratings(mediaType: SeerrMediaType, tmdbID: Int) async throws -> SeerrRatings { throw Boom() }
        func personDetail(tmdbID: Int) async throws -> SeerrPersonDetail { throw Boom() }
        func personCredits(tmdbID: Int) async throws -> SeerrPersonCredits { throw Boom() }
        func removeMovieFromRadarr(tmdbID: Int) async throws -> Bool { true }
        func removeSeriesFromSonarr(tmdbID: Int) async throws -> Bool { true }
    }

    @MainActor private final class Requests: SeerrRequestServiceProtocol {
        var queue: [SeerrRequestFilter: [SeerrRequest]] = [:]
        var mine: [SeerrRequest] = []
        var pauseMore = false
        var pauseFirst = false
        var pauseDelete = false
        var deleteSucceeds = false
        var approval: SeerrRequest?
        var offsets: [Int] = []
        var failQueue = false
        /// A mutation parks here until `open` holds, so the test decides what happens meanwhile.
        var open = false
        var started: Set<String> = []
        private func park(_ name: String) async {
            started.insert(name)
            for _ in 0..<500 where !open { try? await Task.sleep(for: .milliseconds(10)) }
        }
        func createRequest(mediaType: SeerrMediaType, tmdbID: Int, seasons: [Int]?, serverID: Int?, profileID: Int?, rootFolder: String?, languageProfileID: Int?, tags: [Int]?) async throws -> SeerrRequest { throw Boom() }
        func myRequests(userID: Int, take: Int, skip: Int, sort: SeerrRequestSort) async throws -> SeerrRequestsResult {
            if failQueue { throw Boom() }
            let result = page(mine, take: take, skip: skip)
            if skip > 0 && pauseMore { await park("mine") }
            return result
        }
        func allRequests(filter: SeerrRequestFilter, take: Int, skip: Int) async throws -> SeerrRequestsResult {
            if failQueue { throw Boom() }
            let result = page(queue[filter] ?? [], take: take, skip: skip)
            if take > 0 && skip == 0 && pauseFirst { await park("first") }
            if skip > 0 && pauseMore { await park("more") }
            return result
        }
        private func page(_ source: [SeerrRequest], take: Int, skip: Int) -> SeerrRequestsResult {
            if take > 0 { offsets.append(skip) }
            let rows = Array(source.dropFirst(skip).prefix(take))
            let info = SeerrPageInfo(pages: (source.count + 49) / 50, pageSize: 50, results: source.count, page: skip / 50 + 1)
            return SeerrRequestsResult(pageInfo: info, results: rows)
        }
        func approveRequest(requestID: Int) async throws -> SeerrRequest {
            if let approval {
                queue[.pending]?.removeAll { $0.id == requestID }
                return approval
            }
            await park("approve")
            throw Boom()
        }
        func retryRequest(requestID: Int) async throws -> SeerrRequest { throw Boom() }
        func declineRequest(requestID: Int) async throws -> SeerrRequest { throw Boom() }
        func deleteRequest(requestID: Int) async throws {
            if deleteSucceeds {
                if pauseDelete { await park("delete") }
                for filter in Array(queue.keys) { queue[filter]?.removeAll { $0.id == requestID } }
                return
            }
            await park("delete")
            throw Boom()
        }
        func updateRequest(requestID: Int, body: SeerrRequestUpdateBody) async throws -> SeerrRequest { throw Boom() }
    }

    private func request(_ id: Int, status: Int = 1, owner: Int = 1) -> SeerrRequest {
        let json = #"{"id":\#(id),"status":\#(status),"type":"movie","requestedBy":{"id":\#(owner)}}"#
        return try! JSONDecoder().decode(SeerrRequest.self, from: Data(json.utf8))
    }

    private func model(_ requests: Requests) -> CatalogViewModel {
        CatalogViewModel(discoverService: Discover(), requestService: requests, mediaService: Media())
    }

    @Test(arguments: [true, false])
    func providerLoadsAreBoundedAndWarmRefreshUsesNoNetwork(_ usesTVNetworks: Bool) async throws {
        let service = Discover()
        let now = ContinuousClock.now
        let vm = CatalogViewModel(discoverService: service, requestService: Requests(), mediaService: Media())
        let watchIDs = CatalogProviders.networks.compactMap(\.tmdbWatchProviderID)
        let expected = CatalogProviders.studios.count + CatalogProviders.networks.count + (usesTVNetworks ? 0 : watchIDs.count)
        await vm.loadProviderBackdrops(usesTVNetworks: usesTVNetworks, region: "US", now: now)
        #expect(service.calls == expected)
        #expect(service.maxActive <= (usesTVNetworks ? 4 : 8))
        #expect(vm.hiddenNetworkIDs == Set(CatalogProviders.networks.map(\.id)))
        #expect(vm.hiddenStudioIDs == Set(CatalogProviders.studios.map(\.id)))
        await vm.loadProviderBackdrops(usesTVNetworks: usesTVNetworks, region: "US", now: now.advanced(by: .seconds(299)))
        #expect(service.calls == expected)
        let json = #"{"id":7,"mediaType":"movie","backdropPath":"/cover.jpg"}"#
        service.items = [try JSONDecoder().decode(SeerrMedia.self, from: Data(json.utf8))]
        await vm.loadProviderBackdrops(usesTVNetworks: usesTVNetworks, region: "US", now: now.advanced(by: .seconds(300)))
        #expect(service.calls == 2 * expected)
        #expect(vm.hiddenNetworkIDs.isEmpty)
        #expect(vm.hiddenStudioIDs.isEmpty)
        #expect(vm.networkBackdrops.count == CatalogProviders.networks.count)
        #expect(vm.studioBackdrops.count == CatalogProviders.studios.count)
    }

    @Test func partialProviderFailureDoesNotHideTileAndRetriesOnlyThatProvider() async throws {
        let service = Discover()
        let vm = CatalogViewModel(discoverService: service, requestService: Requests(), mediaService: Media())
        let network = try #require(CatalogProviders.networks.first(where: { $0.tmdbWatchProviderID != nil }))
        service.failedMovieProvider = network.tmdbWatchProviderID
        await vm.loadProviderBackdrops(region: "US")
        #expect(!vm.hiddenNetworkIDs.contains(network.id))
        let initialCalls = service.calls
        service.failedMovieProvider = nil
        await vm.loadProviderBackdrops(region: "US")
        #expect(service.calls == initialCalls + 2)
        #expect(vm.hiddenNetworkIDs.contains(network.id))
        await vm.loadProviderBackdrops(region: "GB")
        #expect(service.calls == 2 * initialCalls + 2)
        let newSession = CatalogViewModel(discoverService: service, requestService: Requests(), mediaService: Media())
        await newSession.loadProviderBackdrops(region: "GB")
        #expect(service.calls == 3 * initialCalls + 2)
    }

    @Test func cancelledProviderLoadDoesNotCacheFailuresOrScheduleAllTiles() async {
        let service = Discover()
        service.delay = .seconds(10)
        let vm = CatalogViewModel(discoverService: service, requestService: Requests(), mediaService: Media())
        let load = Task { await vm.loadProviderBackdrops(usesTVNetworks: true) }
        await waitUntil { service.calls > 0 }
        load.cancel()
        await load.value
        #expect(service.calls <= 4)
        #expect(vm.hiddenNetworkIDs.isEmpty)
        service.delay = .zero
        service.calls = 0
        await vm.loadProviderBackdrops(usesTVNetworks: true)
        #expect(service.calls == CatalogProviders.studios.count + CatalogProviders.networks.count)
    }

    @Test func newSeerrSessionDoesNotReuseProviderArtOrVisibilityForTheSameJellyfinProfile() async throws {
        let identity = CacheIdentity(serverID: UUID().uuidString, userID: UUID().uuidString)
        defer { FilterCache.shared.evict(identity: identity) }
        let studio = try #require(CatalogProviders.studios.first)
        let network = try #require(CatalogProviders.networks.first)
        let previous = Discover()
        let json = #"{"id":7,"mediaType":"movie","backdropPath":"/previous.jpg"}"#
        previous.items = [try JSONDecoder().decode(SeerrMedia.self, from: Data(json.utf8))]
        let oldSession = CatalogViewModel(discoverService: previous, requestService: Requests(),
                                          mediaService: Media(), cacheIdentity: identity)
        await oldSession.loadProviderBackdrops(usesTVNetworks: true)
        let studioKey = FilterCacheKey.Catalog.movieStudio(id: studio.id)
        #expect(FilterCache.shared.catalogPage(filterKey: studioKey, identity: identity)?.items.first?.backdropPath == "/previous.jpg")
        FilterCache.shared.setCatalogPage([], totalPages: 1,
            filterKey: FilterCacheKey.Catalog.tvNetwork(id: network.id), identity: identity)

        let service = Discover()
        service.failAllProviders = true
        let nextSession = CatalogViewModel(discoverService: service, requestService: Requests(),
                                           mediaService: Media(), cacheIdentity: identity)
        await nextSession.loadProviderBackdrops(usesTVNetworks: true)
        #expect(nextSession.networkBackdrops.isEmpty)
        #expect(nextSession.studioBackdrops.isEmpty)
        #expect(nextSession.hiddenNetworkIDs.isEmpty)
        #expect(nextSession.hiddenStudioIDs.isEmpty)

        service.failAllProviders = false
        await nextSession.loadProviderBackdrops(usesTVNetworks: true)
        #expect(nextSession.hiddenStudioIDs.contains(studio.id))
        #expect(FilterCache.shared.catalogPage(filterKey: studioKey, identity: identity)?.items.isEmpty == true)
    }

    @Test func aFailedQueueLoadIsAnErrorOfItsOwn() async {
        let requests = Requests()
        requests.failQueue = true
        let vm = model(requests)
        await vm.loadAllRequests()
        #expect(vm.allRequestsError != nil)
        #expect(vm.errorMessage == nil)
        #expect(vm.allRequests.isEmpty)

        requests.failQueue = false
        await vm.loadAllRequests()
        #expect(vm.allRequestsError == nil)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        let fulfilled = condition()
        #expect(fulfilled)
    }

    @Test(arguments: [49, 50, 51])
    func nextPageAfterDeleteHasNoGap(_ count: Int) async throws {
        let requests = Requests()
        requests.deleteSucceeds = true
        requests.queue[.pending] = (1...count).map { request($0) }
        let vm = model(requests)
        await vm.loadAllRequests()
        try #require(vm.allRequests.count == min(count, 50))
        let first = try #require(vm.allRequests.first)
        await vm.deleteRequest(first)
        await vm.loadMoreAllRequests()
        #expect(vm.allRequests.map(\.id) == Array(2...count))
        #expect(requests.offsets == (count == 51 ? [0, 49] : [0]))
    }

    @Test func pendingApprovalRebasesPageAlreadyInFlight() async throws {
        let requests = Requests()
        requests.approval = request(1, status: 2)
        requests.queue[.pending] = (1...52).map { request($0) }
        requests.pauseMore = true
        let vm = model(requests)
        await vm.loadAllRequests()
        let first = try #require(vm.allRequests.first)
        let page = Task { await vm.loadMoreAllRequests() }
        await waitUntil { requests.started.contains("more") }
        await vm.approveRequest(first)
        requests.open = true
        await page.value
        #expect(vm.allRequests.map(\.id) == Array(2...52))
        #expect(requests.offsets == [0, 50, 49])
    }

    @Test func refreshStartedBeforeDeleteCannotRestoreRemovedRow() async throws {
        let requests = Requests()
        requests.queue[.pending] = (1...51).map { request($0) }
        requests.deleteSucceeds = true
        let vm = model(requests)
        await vm.loadAllRequests()
        let first = try #require(vm.allRequests.first)
        requests.pauseFirst = true
        let refresh = Task { await vm.loadAllRequests() }
        await waitUntil { requests.started.contains("first") }
        await vm.deleteRequest(first)
        requests.open = true
        await refresh.value
        #expect(vm.allRequests.map(\.id) == Array(2...51))
    }

    @Test func declinedUsesRawOffsetEvenWhenOnlyOneMatchWasDeleted() async {
        let requests = Requests()
        requests.deleteSucceeds = true
        requests.queue[.all] = (1...51).map { request($0, status: $0 == 1 || $0 == 51 ? 3 : 1) }
        let vm = model(requests)
        await vm.setAllRequestsFilter(.declined)
        #expect(vm.allRequests.map(\.id) == [1])
        await vm.deleteRequest(request(1, status: 3))
        #expect(vm.allRequests.map(\.id) == [51])
        #expect(requests.offsets == [0, 49])
    }

    @Test(arguments: [1, 52])
    func switchingToDeclinedDuringDeleteOnlyRebasesRowsAlreadyRead(_ deletedID: Int) async {
        let requests = Requests()
        requests.deleteSucceeds = true
        requests.pauseDelete = true
        requests.queue[.pending] = [request(deletedID)]
        requests.queue[.all] = (1...52).map { request($0, status: $0 == 2 || $0 == 51 ? 3 : 1) }
        let vm = model(requests)
        await vm.loadAllRequests()
        let pending = request(deletedID)
        let deletion = Task { await vm.deleteRequest(pending) }
        await waitUntil { requests.started.contains("delete") }
        await vm.setAllRequestsFilter(.declined)
        #expect(vm.allRequests.map(\.id) == [2])
        await vm.loadMoreAllRequests()
        requests.open = true
        await deletion.value
        #expect(vm.allRequests.map(\.id) == [2, 51])
        #expect(requests.offsets == [0, 0, deletedID == 1 ? 49 : 50])
    }

    @Test func failedRefillAfterLastVisibleDeleteOffersRetry() async {
        let requests = Requests()
        requests.deleteSucceeds = true
        requests.queue[.all] = (1...51).map { request($0, status: $0 == 1 || $0 == 51 ? 3 : 1) }
        let vm = model(requests)
        await vm.setAllRequestsFilter(.declined)
        requests.failQueue = true
        await vm.deleteRequest(request(1, status: 3))
        #expect(vm.allRequests.isEmpty)
        #expect(vm.allRequestsError != nil)
        requests.failQueue = false
        await vm.loadAllRequests()
        #expect(vm.allRequests.map(\.id) == [51])
        #expect(vm.allRequestsError == nil)
    }

    @Test func alreadyCancelledRefreshCannotClearLoadedLists() async {
        let requests = Requests()
        requests.mine = [request(1)]
        requests.queue[.pending] = [request(2)]
        let vm = model(requests)
        await vm.loadMyRequests(userID: 1)
        await vm.loadAllRequests()
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            await vm.loadMyRequests(userID: 2)
            await vm.setAllRequestsFilter(.approved)
            await vm.loadAllRequests()
        }
        await cancelled.value
        #expect(vm.myRequests.map(\.id) == [1])
        #expect(vm.allRequests.map(\.id) == [2])
        #expect(vm.allRequestsFilter == .pending)
        #expect(requests.offsets == [0, 0])
    }

    @Test func adminPageCannotAppendAfterFilterChange() async {
        let requests = Requests()
        requests.queue[.pending] = (1...51).map { request($0) }
        requests.queue[.approved] = [request(80, status: 2)]
        requests.pauseMore = true
        let vm = model(requests)
        await vm.loadAllRequests()
        let page = Task { await vm.loadMoreAllRequests() }
        await waitUntil { requests.started.contains("more") }
        await vm.setAllRequestsFilter(.approved)
        requests.open = true
        await page.value
        #expect(vm.allRequests.map(\.id) == [80])
        #expect(!vm.isLoadingMoreAllRequests)
    }

    @Test func duplicatePagesDoNotStrandLaterRequests() async {
        let requests = Requests()
        let rows = Array(repeating: request(1), count: 100) + [request(2), request(2)]
        requests.queue[.pending] = rows
        requests.mine = rows
        let vm = model(requests)
        await vm.loadAllRequests()
        await vm.loadMoreAllRequests()
        await vm.loadMyRequests(userID: 1)
        await vm.loadMoreMyRequests()
        #expect(vm.allRequests.map(\.id) == [1, 2])
        #expect(vm.myRequests.map(\.id) == [1, 2])
        #expect(!vm.hasMoreMyRequests)
    }

    @Test(arguments: [1, 2])
    func refreshingMyRequestsDiscardsAnOlderPage(_ newUser: Int) async {
        let requests = Requests()
        requests.mine = (1...51).map { request($0) }
        requests.pauseMore = true
        let vm = CatalogViewModel(discoverService: Discover(), requestService: requests,
            mediaService: Media(), requiresRequesterMatch: true)
        await vm.loadMyRequests(userID: 1)
        let page = Task { await vm.loadMoreMyRequests() }
        await waitUntil { requests.started.contains("mine") }
        requests.mine = Array(repeating: request(8, owner: 9), count: 50) + [request(99, owner: newUser)]
        await vm.loadMyRequests(userID: newUser)
        requests.open = true
        await page.value
        #expect(vm.myRequests.map(\.id) == [99])
        #expect(!vm.hasMoreMyRequests)
        #expect(!vm.isLoadingMoreRequests)
    }

    @Test func cancelledPageAndFailedRefreshKeepCursorForRetry() async {
        let requests = Requests()
        requests.mine = (1...51).map { request($0) }
        requests.pauseMore = true
        let vm = model(requests)
        await vm.loadMyRequests(userID: 1)
        let page = Task { await vm.loadMoreMyRequests() }
        await waitUntil { requests.started.contains("mine") }
        page.cancel()
        requests.open = true
        await page.value
        requests.failQueue = true
        await vm.loadMyRequests(userID: 1)
        #expect(vm.hasMoreMyRequests)
        #expect(vm.myRequests.count == 50)
        requests.failQueue = false
        await vm.loadMoreMyRequests()
        #expect(vm.myRequests.map(\.id) == Array(1...51))
    }

    /// A failed approve changes nothing, so it must not put an older list back (CAT-207, R-CATALOG-6).
    @Test func aFailedApproveLeavesTheCurrentListAlone() async {
        let requests = Requests()
        requests.queue[.pending] = [request(1), request(2)]
        requests.queue[.approved] = [request(3)]
        let vm = model(requests)
        await vm.loadAllRequests()

        let approve = Task { await vm.approveRequest(vm.allRequests[0]) }
        await waitUntil { requests.started.contains("approve") }
        await vm.setAllRequestsFilter(.approved)
        requests.open = true
        await approve.value

        #expect(vm.allRequests.map(\.id) == [3])
    }

    /// A failed delete puts back the one row it took out, not the whole older list.
    @Test func aFailedDeleteReinsertsOnlyItsRowAndKeepsLaterChanges() async {
        let requests = Requests()
        requests.queue[.pending] = [request(1), request(2), request(3)]
        let vm = model(requests)
        await vm.loadAllRequests()

        let delete = Task { await vm.deleteRequest(vm.allRequests[1]) }
        await waitUntil { requests.started.contains("delete") }
        #expect(vm.allRequests.map(\.id) == [1, 3])
        requests.open = true
        await delete.value

        #expect(vm.allRequests.map(\.id) == [1, 2, 3])
    }

    @Test func aFailedDeleteDoesNotTouchAListAReloadReplaced() async {
        let requests = Requests()
        requests.queue[.pending] = [request(1), request(2)]
        requests.queue[.approved] = [request(3)]
        let vm = model(requests)
        await vm.loadAllRequests()

        let delete = Task { await vm.deleteRequest(vm.allRequests[0]) }
        await waitUntil { requests.started.contains("delete") }
        await vm.setAllRequestsFilter(.approved)
        requests.open = true
        await delete.value

        #expect(vm.allRequests.map(\.id) == [3])
    }
}
