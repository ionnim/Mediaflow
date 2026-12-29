import Foundation
import Observation

@MainActor
@Observable
final class CatalogViewModel {

    struct PagedSection {
        var items: [SeerrMedia] = []
        var currentPage: Int = 0
        var totalPages: Int = 1
        var isLoading = false

        var hasMore: Bool { currentPage < totalPages }
    }

    var trending = PagedSection()
    var popularMovies = PagedSection()
    var popularTV = PagedSection()
    var upcomingMovies = PagedSection()
    var upcomingTV = PagedSection()
    /// Genre slider lists from `/discover/genreslider/{movie,tv}`; each entry carries backdrop paths for a hero-image tile.
    var movieGenres: [SeerrGenreSlide] = []
    var tvGenres: [SeerrGenreSlide] = []
    /// Sample backdrop path per network/studio TMDB id, resolved in the background after first discover load (page-1 first-result backdrop).
    var networkBackdrops: [Int: String] = [:]
    var studioBackdrops: [Int: String] = [:]
    /// Provider pages confirmed empty in the current Seerr session.
    private(set) var hiddenNetworkIDs: Set<Int> = []
    private(set) var hiddenStudioIDs: Set<Int> = []
    var myRequests: [SeerrRequest] = []
    var isLoadingMoreRequests: Bool = false
    private var myRequestsTotal: Int = 0
    private var myRequestsSkip: Int = 0
    private var myRequestsUserID: Int?
    private var myRequestsGeneration = 0
    var hasMoreMyRequests: Bool { myRequestsSkip < myRequestsTotal }
    var hasRequestPosters: Bool { myRequests.contains { $0.catalogMedia != nil } }

    // MARK: - All requests
    // The catalog owns one scope for the lifetime of a Seerr session. Only an administrator
    // may use the global endpoint, even if the account has MANAGE_REQUESTS.
    enum RequestAccess: Equatable {
        case unavailable, personal(Int), administrator

        init(_ user: SeerrUser?) {
            guard let user, user.id > 0 else { self = .unavailable; return }
            self = user.isAdmin ? .administrator : .personal(user.id)
        }
    }

    let requestAccess: RequestAccess
    var allRequests: [SeerrRequest] = []
    var allRequestsFilter: SeerrRequestFilter = .pending
    /// Per-filter total for chip badges; fetched in parallel on load + after each mutation, no full reload.
    var allRequestsCounts: [SeerrRequestFilter: Int] = [:]
    var isLoadingAllRequests: Bool = false
    var isLoadingMoreAllRequests: Bool = false
    /// Toast surface for `CatalogAllRequestsView`; set by the admin actions, consumed via `.onChange`, cleared after a display window.
    enum AdminRequestOutcome: Equatable {
        case approved
        case declined
        case deleted
        case updated
        case failed(message: String)
        case permissionDenied
    }
    var lastAdminRequestOutcome: AdminRequestOutcome?
    private var allRequestsTotal: Int = 0
    private var allRequestsSkip: Int = 0
    /// Bumped by every loadAllRequests; stale responses (e.g. filter-chip tap mid-flight) check it and discard instead of landing in the new filter's list.
    private var allRequestsGeneration = 0
    private var adminRevision = 0
    private var pendingAdminChanges = 0
    private var deferredAdminPage = false
    // Track only in-flight deletes. A filter change can include their IDs in the
    // raw offset even if the new client-side filter hides those rows.
    @ObservationIgnored private var deletionInRawPage: [Int: Bool] = [:]
    private let allRequestsPageSize: Int = 50

    /// Per-request enrichment by tmdbID, populated in the background after loadMyRequests so rows swap "#42" placeholders for title/year/poster as detail fetches return.
    var requestMovieDetails: [Int: SeerrMovieDetail] = [:]
    var requestTVDetails: [Int: SeerrTVDetail] = [:]

    var isLoadingDiscover = false
    private(set) var finishedFirstDiscover = false
    var isLoadingRequests = false
    var errorMessage: String?
    var myRequestsError: String?
    /// The admin queue's own load failure. It used to land in `errorMessage`, which this view never
    /// reads, so a failed load looked like an empty queue (CAT-206).
    var allRequestsError: String?

    private let discoverService: SeerrDiscoverServiceProtocol
    private let requestService: SeerrRequestServiceProtocol
    private let mediaService: SeerrMediaServiceProtocol
    /// Scope for the cached discover pages. Seerr's data is TMDB-shaped, but its session is per Jellyfin identity, so the pages belong to one profile like the Home tiles do. nil leaves them uncached.
    private let cacheIdentity: CacheIdentity?

    #if os(iOS) || os(tvOS)
    func mobileProviders(isStudio: Bool) -> [CatalogProvider] {
        let providers = isStudio ? CatalogProviders.studios : CatalogProviders.networks
        let hidden = isStudio ? hiddenStudioIDs : hiddenNetworkIDs
        return providers.filter { !hidden.contains($0.id) }
    }
    #endif

    #if os(iOS) || os(tvOS)
    var mobileSections: [CatalogBrowseSection: [SeerrMedia]] = [:]

    // A missing page is still loading. Keep a confirmed empty page hidden even during a refresh.
    func showsUpcomingRow(_ section: CatalogBrowseSection) -> Bool {
        mobileSections[section]?.isEmpty != true || upcomingLoadFailures.contains(section)
    }
    #endif
    private static let upcomingSections: [CatalogBrowseSection] = [.upcomingMovies, .upcomingTV]
    private var upcomingFirstPageLoads: [CatalogBrowseSection: Task<SeerrDiscoverResult, Error>] = [:]
    private(set) var upcomingLoadFailures: Set<CatalogBrowseSection> = []

    var watchlist: [SeerrMedia] = []
    var isLoadingWatchlist = false
    var watchlistIsReady = false
    var watchlistLoadError: String?
    var watchlistChangeError: String?
    private(set) var changingWatchlistKeys = Set<String>()

    init(
        discoverService: SeerrDiscoverServiceProtocol,
        requestService: SeerrRequestServiceProtocol,
        mediaService: SeerrMediaServiceProtocol,
        cacheIdentity: CacheIdentity? = nil,
        requestAccess: RequestAccess = .unavailable
    ) {
        self.discoverService = discoverService
        self.requestService = requestService
        self.mediaService = mediaService
        self.cacheIdentity = cacheIdentity
        self.requestAccess = requestAccess
        if case .personal = requestAccess { allRequestsFilter = .all }
    }

    // MARK: - Request enrichment

    func title(for request: SeerrRequest) -> String? {
        guard let tmdbID = request.media?.tmdbId else { return nil }
        switch request.type {
        case .movie:  return requestMovieDetails[tmdbID]?.title ?? requestMovieDetails[tmdbID]?.originalTitle
        case .tv:     return requestTVDetails[tmdbID]?.name ?? requestTVDetails[tmdbID]?.originalName
        case .person, .unknown: return nil
        }
    }

    func year(for request: SeerrRequest) -> String? {
        guard let tmdbID = request.media?.tmdbId else { return nil }
        switch request.type {
        case .movie:  return requestMovieDetails[tmdbID]?.displayYear
        case .tv:     return requestTVDetails[tmdbID]?.displayYear
        case .person, .unknown: return nil
        }
    }

    func delivery(for request: SeerrRequest) -> SeerrDelivery? {
        guard request.isOpen, let media = request.media, let id = media.tmdbId,
              media.status != .available || request.is4k == true else { return nil }
        let movie = request.type == .movie ? requestMovieDetails[id] : nil
        let series = request.type == .tv ? requestTVDetails[id] : nil
        let info = movie?.mediaInfo ?? series?.mediaInfo
        let downloads = request.is4k == true
            ? media.downloadStatus4k ?? info?.downloadStatus4k
            : media.downloadStatus ?? info?.downloadStatus
        return SeerrDelivery.next(request.type, seasons: request.seasons?.map(\.seasonNumber), downloads: downloads,
                                  movie: movie, series: series)
    }

    func posterURL(for request: SeerrRequest, using imageURLs: SeerrImageURL) -> URL? {
        guard let tmdbID = request.media?.tmdbId else { return nil }
        let path: String?
        switch request.type {
        case .movie:  path = requestMovieDetails[tmdbID]?.posterPath
        case .tv:     path = requestTVDetails[tmdbID]?.posterPath
        case .person, .unknown: path = nil
        }
        return imageURLs.poster(path: path, size: .w342)
    }

    #if os(iOS) || os(tvOS)
    func refreshMobileCatalog(userID: Int?) async {
        async let discover: Void = loadMobileDiscover()
        async let watchlist: Void = loadWatchlist()
        if let userID { await loadMyRequests(userID: userID) }
        _ = await (discover, watchlist)
    }

    func loadMobileDiscover() async {
        guard !isLoadingDiscover else { return }
        isLoadingDiscover = true
        errorMessage = nil
        let sections: [CatalogBrowseSection] = [
            .trending, .hiddenGems, .audienceFavoritesTV
        ]
        if let cacheIdentity {
            for section in Self.upcomingSections where mobileSections[section] == nil {
                let key = CatalogFilter.browse(section).cacheKey
                if let cached = FilterCache.shared.catalogPage(filterKey: key, identity: cacheIdentity), !cached.items.isEmpty {
                    mobileSections[section] = cached.items
                }
            }
        }
        async let genres: Void = loadGenres()
        async let upcoming: Void = refreshUpcomingSections()
        // Keep the section with its request. In optimized builds the task group's
        // (section, Result) tuple could report every completed page as trending.
        await withTaskGroup(of: Void.self) { group in
            for section in sections {
                group.addTask { await self.loadMobileSection(section) }
            }
        }
        _ = await (genres, upcoming)
        // A slow provider feed should not block Retry on the main shelves.
        // Provider requests already have their own in-flight guard.
        isLoadingDiscover = false
        guard !Task.isCancelled else { return }
        finishedFirstDiscover = true
        // The mobile and TV network directories list broadcasters, independent
        // of a device's regional streaming rights. Keep their thumbnails in
        // the same cache as the directory's TV results.
        await loadProviderBackdrops(usesTVNetworks: true)
    }

    private func loadMobileSection(_ section: CatalogBrowseSection) async {
        do {
            let page = try await discoverService.browse(section, page: 1)
            guard !Task.isCancelled else { return }
            let items = Self.distinctTitles(page.results)
            mobileSections[section] = items
            if let cacheIdentity {
                FilterCache.shared.setCatalogPage(items, totalPages: page.totalPages,
                    filterKey: CatalogFilter.browse(section).cacheKey, identity: cacheIdentity)
            }
        } catch {
            guard !Task.isCancelled, section == .trending else { return }
            errorMessage = ErrorText.user(for: error)
        }
    }
    #endif

    func isLoadingUpcoming(_ section: CatalogBrowseSection) -> Bool {
        upcomingFirstPageLoads[section] != nil
    }

    func cancelUpcomingLoads() {
        for load in upcomingFirstPageLoads.values { load.cancel() }
    }

    func refreshUpcomingSections(missingOnly: Bool = false) async {
        await withTaskGroup(of: Void.self) { group in
            for section in Self.upcomingSections where !missingOnly || upcomingIsEmpty(section) {
                group.addTask { await self.refreshUpcomingSection(section) }
            }
        }
    }

    func refreshUpcomingSection(_ section: CatalogBrowseSection) async {
        _ = try? await upcomingFirstPage(for: section)
    }

    /// The shelf and the full list share their first-page request and its result.
    func upcomingFirstPage(for section: CatalogBrowseSection) async throws -> SeerrDiscoverResult {
        try Task.checkCancellation()
        if let load = upcomingFirstPageLoads[section] { return try await load.value }

        let load = Task {
            defer { upcomingFirstPageLoads[section] = nil }
            do {
                let result = try await discoverService.browse(section, page: 1)
                try Task.checkCancellation()
                let items = Self.distinctTitles(result.results)
                #if os(iOS) || os(tvOS)
                mobileSections[section] = items
                #else
                let row = PagedSection(items: items, currentPage: 1, totalPages: result.totalPages)
                if section == .upcomingMovies { upcomingMovies = row } else { upcomingTV = row }
                #endif
                upcomingLoadFailures.remove(section)
                if let cacheIdentity {
                    FilterCache.shared.setCatalogPage(items, totalPages: result.totalPages,
                        filterKey: CatalogFilter.browse(section).cacheKey, identity: cacheIdentity)
                }
                return SeerrDiscoverResult(page: result.page, totalPages: result.totalPages,
                                           totalResults: result.totalResults, results: items)
            } catch {
                if !Task.isCancelled, !(error is CancellationError) { upcomingLoadFailures.insert(section) }
                throw error
            }
        }
        upcomingFirstPageLoads[section] = load
        return try await load.value
    }

    private func upcomingIsEmpty(_ section: CatalogBrowseSection) -> Bool {
        #if os(iOS) || os(tvOS)
        mobileSections[section]?.isEmpty ?? true
        #else
        section == .upcomingMovies ? upcomingMovies.items.isEmpty : upcomingTV.items.isEmpty
        #endif
    }

    private static func distinctTitles(_ items: [SeerrMedia]) -> [SeerrMedia] {
        var seen = Set<String>()
        return items.filter { ($0.mediaType == .movie || $0.mediaType == .tv) && seen.insert($0.stableKey).inserted }
    }

    func loadWatchlist() async {
        guard !isLoadingWatchlist, changingWatchlistKeys.isEmpty else { return }
        isLoadingWatchlist = true
        watchlistLoadError = nil
        defer { isLoadingWatchlist = false }

        do {
            let first = try await discoverService.watchlist(page: 1)
            var entries = first.results
            if first.totalPages > 1 {
                for page in 2...first.totalPages {
                    try Task.checkCancellation()
                    entries += try await discoverService.watchlist(page: page).results
                }
            }
            try Task.checkCancellation()
            var keys = Set<String>()
            watchlist = entries.compactMap { entry in
                guard let id = entry.tmdbId, id > 0, entry.mediaType == .movie || entry.mediaType == .tv else {
                    return nil
                }
                let media = SeerrMedia.stub(tmdbID: id, mediaType: entry.mediaType, title: entry.title)
                return keys.insert(media.stableKey).inserted ? media : nil
            }
            watchlistIsReady = true
        } catch {
            if !Task.isCancelled { watchlistLoadError = ErrorText.user(for: error) }
        }
    }

    func toggleWatchlist(_ media: SeerrMedia) async {
        let key = media.stableKey
        guard watchlistIsReady, !isLoadingWatchlist, changingWatchlistKeys.insert(key).inserted else { return }
        defer { changingWatchlistKeys.remove(key) }
        let saved = watchlist.contains(media)
        do {
            try await discoverService.setWatchlisted(media, saved: !saved)
            if saved {
                watchlist.removeAll { $0 == media }
            } else {
                watchlist.insert(media, at: 0)
            }
        } catch {
            if !Task.isCancelled { watchlistChangeError = ErrorText.user(for: error) }
        }
    }

    #if os(iOS) || os(tvOS)
    func genrePosters(for filter: CatalogFilter) async -> [String] {
        await Self.genrePosters(for: filter, discoverService: discoverService, cacheIdentity: cacheIdentity)
    }

    static func genrePosters(for filter: CatalogFilter, discoverService: SeerrDiscoverServiceProtocol,
                             cacheIdentity: CacheIdentity?) async -> [String] {
        if let cacheIdentity,
           let cached = FilterCache.shared.catalogPage(filterKey: filter.cacheKey, identity: cacheIdentity) {
            return Self.posterPaths(in: cached.items)
        }
        let result: SeerrDiscoverResult?
        switch filter {
        case .movieGenre(let id, _):
            result = try? await discoverService.moviesByGenre(genreID: id, page: 1)
        case .tvGenre(let id, _):
            result = try? await discoverService.tvByGenre(genreID: id, page: 1)
        default:
            return []
        }
        guard let result, !Task.isCancelled else { return [] }
        if let cacheIdentity {
            FilterCache.shared.setCatalogPage(result.results, totalPages: result.totalPages,
                                             filterKey: filter.cacheKey, identity: cacheIdentity)
        }
        return Self.posterPaths(in: result.results)
    }

    private static func posterPaths(in items: [SeerrMedia]) -> [String] {
        var paths: [String] = []
        for item in items {
            guard let path = item.posterPath, !path.isEmpty, !paths.contains(path) else { continue }
            paths.append(path)
            if paths.count == 2 { break }
        }
        return paths
    }
    #endif

    func loadDiscover() async {
        // First-page bulk load of every row in parallel; later pages via loadMore(row:) on demand.
        guard !isLoadingDiscover else { return }
        isLoadingDiscover = true
        errorMessage = nil

        trending = PagedSection()
        popularMovies = PagedSection()
        popularTV = PagedSection()
        async let upcoming: Void = refreshUpcomingSections()
        do {
            async let trendingTask = discoverService.trending(page: 1)
            async let moviesTask = discoverService.popularMovies(page: 1)
            async let tvTask = discoverService.popularTV(page: 1)
            let (t, m, tv) = try await (trendingTask, moviesTask, tvTask)
            try Task.checkCancellation()
            trending = PagedSection(items: t.results, currentPage: 1, totalPages: t.totalPages)
            popularMovies = PagedSection(items: m.results, currentPage: 1, totalPages: m.totalPages)
            popularTV = PagedSection(items: tv.results, currentPage: 1, totalPages: tv.totalPages)
        } catch {
            if !Task.isCancelled { errorMessage = ErrorText.user(for: error) }
        }
        await upcoming
        isLoadingDiscover = false
        guard !Task.isCancelled else { return }
        finishedFirstDiscover = true

        // Let rows render immediately. Keep background work inside the session task
        // so resetCatalog() also cancels old-profile requests and cache writes.
        async let genres: Void = loadGenres()
        await loadProviderBackdrops()
        await genres
    }

    private func loadGenres() async {
        async let movieTask = try? discoverService.movieGenres()
        async let tvTask = try? discoverService.tvGenres()
        let (movie, tv) = await (movieTask, tvTask)
        if let movie { movieGenres = movie }
        if let tv { tvGenres = tv }
    }

    // CatalogView recreates the model on Seerr account and server changes.
    // FilterCache only knows the Jellyfin identity. Neither provider artwork nor
    // visibility may be seeded from a page fetched by an earlier Seerr session.
    @ObservationIgnored private var providerScope: ProviderScope?
    @ObservationIgnored private var providerRun: UUID?
    @ObservationIgnored private var providerExpiry: [String: ContinuousClock.Instant] = [:]

    private struct ProviderScope: Equatable {
        let region: String
        let usesTVNetworks: Bool
    }

    private struct ProviderTile: Sendable {
        let id: Int
        let isStudio: Bool
        let watchID: Int?
        let key: String
    }

    private struct ProviderPage: Sendable {
        let tile: ProviderTile
        let items: [SeerrMedia]
        let totalPages: Int
        let backdrop: String?
        let complete: Bool
    }

    func loadProviderBackdrops(
        usesTVNetworks: Bool = false,
        region: String = Locale.current.region?.identifier ?? "US",
        now: ContinuousClock.Instant = .now
    ) async {
        let scope = ProviderScope(region: region, usesTVNetworks: usesTVNetworks)
        let changed = providerScope != scope
        guard !Task.isCancelled, changed || providerRun == nil else { return }
        let run = UUID()
        providerRun = run
        defer { if providerRun == run { providerRun = nil } }

        let networks = CatalogProviders.networks.map { provider in
            let watchID = usesTVNetworks ? nil : provider.tmdbWatchProviderID
            let key = watchID.map { FilterCacheKey.Catalog.streamingService(watchProviderID: $0, region: region) }
                ?? FilterCacheKey.Catalog.tvNetwork(id: provider.id)
            return ProviderTile(id: provider.id, isStudio: false, watchID: watchID, key: key)
        }
        let studios = CatalogProviders.studios.map {
            ProviderTile(id: $0.id, isStudio: true, watchID: nil, key: FilterCacheKey.Catalog.movieStudio(id: $0.id))
        }
        // Begin with the leading tiles of both rows instead of waiting for all networks before studios.
        var tiles: [ProviderTile] = []
        for index in 0..<max(networks.count, studios.count) {
            if studios.indices.contains(index) { tiles.append(studios[index]) }
            if networks.indices.contains(index) { tiles.append(networks[index]) }
        }
        if changed {
            providerScope = scope
            providerExpiry.removeAll()
            networkBackdrops = [:]
            studioBackdrops = [:]
            hiddenNetworkIDs = []
            hiddenStudioIDs = []
        }

        // At most four tiles (eight service calls when each needs movies + TV).
        var pending = tiles.filter { (providerExpiry[$0.key] ?? now) <= now }.makeIterator()
        await withTaskGroup(of: ProviderPage.self) { group in
            for _ in 0..<4 {
                guard let tile = pending.next() else { break }
                group.addTask { [discoverService] in
                    await Self.fetchProvider(tile, region: region, service: discoverService)
                }
            }
            while let page = await group.next() {
                guard providerRun == run, !Task.isCancelled else {
                    group.cancelAll()
                    return
                }
                // A failed half of a streaming request cannot prove the tile empty.
                if page.complete || !page.items.isEmpty { showProviderPage(page) }
                if page.complete {
                    providerExpiry[page.tile.key] = now.advanced(by: .seconds(300))
                    if let cacheIdentity {
                        FilterCache.shared.setCatalogPage(page.items, totalPages: page.totalPages,
                            filterKey: page.tile.key, identity: cacheIdentity)
                    }
                }
                if let tile = pending.next() {
                    group.addTask { [discoverService] in
                        await Self.fetchProvider(tile, region: region, service: discoverService)
                    }
                }
            }
        }
    }

    private static func fetchProvider(
        _ tile: ProviderTile, region: String, service: SeerrDiscoverServiceProtocol
    ) async -> ProviderPage {
        if let watchID = tile.watchID {
            async let moviesTask = try? service.moviesByWatchProvider(providerID: watchID, region: region, page: 1)
            async let tvTask = try? service.tvByWatchProvider(providerID: watchID, region: region, page: 1)
            let (movies, tv) = await (moviesTask, tvTask)
            let items = (movies?.results ?? []) + (tv?.results ?? [])
            var complete = movies != nil && tv != nil
            var backdrop = items.first(where: { $0.backdropPath != nil })?.backdropPath
            // A regional result with zero titles will be hidden. No need for a fallback image.
            if !items.isEmpty && backdrop == nil && !Task.isCancelled {
                let fallback = try? await service.tvByNetwork(networkID: tile.id, page: 1)
                backdrop = fallback?.results.first(where: { $0.backdropPath != nil })?.backdropPath
                complete = complete && fallback != nil
            }
            return ProviderPage(tile: tile, items: items, totalPages: max(1, movies?.totalPages ?? 0, tv?.totalPages ?? 0),
                backdrop: backdrop, complete: complete)
        }
        let page: SeerrDiscoverResult?
        if tile.isStudio {
            page = try? await service.moviesByStudio(studioID: tile.id, page: 1)
        } else {
            page = try? await service.tvByNetwork(networkID: tile.id, page: 1)
        }
        return ProviderPage(tile: tile, items: page?.results ?? [], totalPages: max(page?.totalPages ?? 1, 1),
            backdrop: page?.results.first(where: { $0.backdropPath != nil })?.backdropPath, complete: page != nil)
    }

    private func showProviderPage(_ page: ProviderPage) {
        let id = page.tile.id
        if page.tile.isStudio {
            if page.items.isEmpty { hiddenStudioIDs.insert(id) }
            else { hiddenStudioIDs.remove(id) }
            if page.complete || page.backdrop != nil { studioBackdrops[id] = page.backdrop }
        } else {
            if page.items.isEmpty { hiddenNetworkIDs.insert(id) }
            else { hiddenNetworkIDs.remove(id) }
            if page.complete || page.backdrop != nil { networkBackdrops[id] = page.backdrop }
        }
    }

    enum DiscoverRow {
        case trending, movies, tv, upcomingMovies, upcomingTV
    }

    /// Load the next page for one row (on scroll-near-end). Dedupes against current items: Seerr repeats entries across adjacent pages when the list shifts.
    func loadMore(row: DiscoverRow) async {
        var section = section(for: row)
        guard !section.isLoading, section.hasMore else { return }

        section.isLoading = true
        updateSection(row, to: section)

        do {
            let nextPage = section.currentPage + 1
            let result: SeerrDiscoverResult
            switch row {
            case .trending:
                result = try await discoverService.trending(page: nextPage)
            case .movies:
                result = try await discoverService.popularMovies(page: nextPage)
            case .tv:
                result = try await discoverService.popularTV(page: nextPage)
            case .upcomingMovies:
                result = try await discoverService.upcomingMovies(page: nextPage)
            case .upcomingTV:
                result = try await discoverService.upcomingTV(page: nextPage)
            }

            let existingKeys = Set(section.items.map(\.stableKey))
            let additions = result.results.filter { !existingKeys.contains($0.stableKey) }

            section.items.append(contentsOf: additions)
            section.currentPage = result.page
            section.totalPages = result.totalPages
            section.isLoading = false
            updateSection(row, to: section)
        } catch {
            section.isLoading = false
            updateSection(row, to: section)
            // Swallow pagination errors; page 1 stays visible, a mid-scroll banner would jar.
        }
    }

    func loadMyRequests(userID: Int) async {
        guard !Task.isCancelled else { return }
        myRequestsGeneration &+= 1
        let generation = myRequestsGeneration
        if myRequestsUserID != userID {
            myRequests = []
            myRequestsSkip = 0
            myRequestsTotal = 0
            myRequestsUserID = userID
        }
        isLoadingRequests = true
        isLoadingMoreRequests = false
        myRequestsError = nil
        defer { if generation == myRequestsGeneration { isLoadingRequests = false } }

        do {
            try await fetchMyRequests(userID: userID, generation: generation, replacing: true)
        } catch {
            guard generation == myRequestsGeneration, !Task.isCancelled, !(error is CancellationError) else { return }
            myRequestsError = ErrorText.user(for: error)
        }
    }

    /// Next page for "My Requests" (mirrors loadMoreAllRequests): prolific users have more than one
    /// page, so the tab must paginate instead of capping at the first 50.
    func loadMoreMyRequests() async {
        guard let userID = myRequestsUserID,
              hasMoreMyRequests,
              !isLoadingMoreRequests,
              !isLoadingRequests else { return }
        let generation = myRequestsGeneration
        isLoadingMoreRequests = true
        defer { if generation == myRequestsGeneration { isLoadingMoreRequests = false } }

        // Mid-scroll errors leave the visible page and its cursor available for a retry.
        try? await fetchMyRequests(userID: userID, generation: generation, replacing: false)
    }

    private func fetchMyRequests(userID: Int, generation: Int, replacing: Bool) async throws {
        var skip = replacing ? 0 : myRequestsSkip
        var seen = replacing ? Set<Int>() : Set(myRequests.map(\.id))
        // Skip pages consisting entirely of duplicates or foreign requests.
        // Commit rows and cursor together so a failed refresh can still be retried.
        while generation == myRequestsGeneration {
            try Task.checkCancellation()
            let result = try await requestService.myRequests(
                userID: userID,
                take: 50,
                skip: skip,
                sort: .added
            )
            guard generation == myRequestsGeneration, !Task.isCancelled else { return }
            let additions = ownRequests(in: result.results, userID: userID)
                .filter { seen.insert($0.id).inserted }
            skip += result.results.count
            let total = result.results.isEmpty ? skip : result.pageInfo.results
            if additions.isEmpty && skip < total { continue }
            if replacing { myRequests = additions }
            else { myRequests.append(contentsOf: additions) }
            myRequestsTotal = total
            myRequestsSkip = skip
            if !additions.isEmpty { Task { await enrichRequestMetadata(for: additions) } }
            return
        }
    }

    private func ownRequests(in requests: [SeerrRequest], userID: Int) -> [SeerrRequest] {
        requests.filter { $0.requestedBy?.id == userID }
    }

    func delivery(for entry: SeerrQueueSnapshot.Entry) -> SeerrDelivery? {
        guard !entry.attention else { return nil }
        let movie = entry.mediaType == .movie ? requestMovieDetails[entry.mediaId] : nil
        let series = entry.mediaType == .tv ? requestTVDetails[entry.mediaId] : nil
        return SeerrDelivery.next(entry.mediaType, seasons: entry.seasons,
                                  downloads: (movie?.mediaInfo ?? series?.mediaInfo)?.downloadStatus,
                                  movie: movie, series: series)
    }

    func loadQueueDetails(_ rows: [SeerrQueueSnapshot.Entry]) async {
        await enrichTitles(rows.filter { !$0.attention }.map { .stub(tmdbID: $0.mediaId, mediaType: $0.mediaType) })
    }

    func enrichRequestMetadata(for requests: [SeerrRequest]) async {
        await enrichTitles(requests.compactMap(\.catalogMedia))
    }

    private func enrichTitles(_ titles: [SeerrMedia]) async {
        // Dedupe not-yet-enriched tmdbIDs, then fetch details in parallel; row bodies read through the dicts and update as entries land.
        var movieIDs = Set<Int>()
        var tvIDs = Set<Int>()
        for item in titles {
            let tmdbID = item.id
            switch item.mediaType {
            case .movie:
                if requestMovieDetails[tmdbID] == nil { movieIDs.insert(tmdbID) }
            case .tv:
                if requestTVDetails[tmdbID] == nil { tvIDs.insert(tmdbID) }
            case .person, .unknown:
                break
            }
        }

        await withTaskGroup(of: Void.self) { group in
            for id in movieIDs {
                group.addTask { [weak self] in
                    guard let detail = try? await self?.mediaService.movieDetail(tmdbID: id) else { return }
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        self?.requestMovieDetails[id] = detail
                    }
                }
            }
            for id in tvIDs {
                group.addTask { [weak self] in
                    guard let detail = try? await self?.mediaService.tvDetail(tmdbID: id) else { return }
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        self?.requestTVDetails[id] = detail
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func section(for row: DiscoverRow) -> PagedSection {
        switch row {
        case .trending: trending
        case .movies: popularMovies
        case .tv: popularTV
        case .upcomingMovies: upcomingMovies
        case .upcomingTV: upcomingTV
        }
    }

    private func updateSection(_ row: DiscoverRow, to new: PagedSection) {
        switch row {
        case .trending: trending = new
        case .movies: popularMovies = new
        case .tv: popularTV = new
        case .upcomingMovies: upcomingMovies = new
        case .upcomingTV: upcomingTV = new
        }
    }

    // MARK: - Admin requests

    /// Jellyseerr exposes no server-side "declined" request filter (its filters are all/pending/approved/
    /// available/processing/unavailable/failed); declined requests only come back under `all`. So the
    /// Declined tab queries `all` on the server and keeps status == .declined client-side. Works
    /// regardless of the server's filter support.
    private func serverFilter(for filter: SeerrRequestFilter) -> SeerrRequestFilter {
        filter == .declined ? .all : filter
    }

    private func applyClientFilter(_ requests: [SeerrRequest], for filter: SeerrRequestFilter) -> [SeerrRequest] {
        filter == .declined ? requests.filter { $0.status == .declined } : requests
    }

    private func resetAdminCursor() {
        allRequestsSkip = 0
        allRequestsTotal = 0
        deletionInRawPage = deletionInRawPage.mapValues { _ in false }
    }

    func loadAllRequests() async {
        guard requestAccess != .unavailable, !Task.isCancelled else { return }
        // Supersede via generation, not an `!isLoadingAllRequests` guard: a chip tap during the initial load otherwise no-op'd the new filter and the in-flight response self-dropped, leaving an empty list.
        allRequestsGeneration &+= 1
        let generation = allRequestsGeneration
        resetAdminCursor()
        allRequests = []
        allRequestsError = nil
        isLoadingAllRequests = true
        isLoadingMoreAllRequests = false
        deferredAdminPage = false
        defer {
            if generation == allRequestsGeneration { isLoadingAllRequests = false }
        }

        do {
            try await fetchAdminPage(generation: generation)
        } catch {
            guard generation == allRequestsGeneration, !Task.isCancelled, !(error is CancellationError) else { return }
            allRequestsError = ErrorText.user(for: error)
        }
    }

    func loadMoreAllRequests() async {
        guard allRequestsSkip < allRequestsTotal,
              !isLoadingMoreAllRequests,
              !isLoadingAllRequests else { return }
        guard pendingAdminChanges == 0 else {
            deferredAdminPage = true
            return
        }
        let generation = allRequestsGeneration
        isLoadingMoreAllRequests = true
        defer { if generation == allRequestsGeneration { isLoadingMoreAllRequests = false } }
        do {
            try await fetchAdminPage(generation: generation)
        } catch {
            // After deleting the last visible match there is no row left to trigger a retry.
            guard generation == allRequestsGeneration, allRequests.isEmpty,
                  !Task.isCancelled, !(error is CancellationError) else { return }
            allRequestsError = ErrorText.user(for: error)
        }
    }

    private func fetchAdminPage(generation: Int) async throws {
        let filter = allRequestsFilter
        let server = serverFilter(for: filter)
        var seen = Set(allRequests.map(\.id))
        // The raw cursor includes duplicates and all rows excluded by the Declined chip.
        // Pull through pages with no new matches, otherwise no new row can trigger onAppear.
        while true {
            try Task.checkCancellation()
            let skip = allRequestsSkip
            let revision = adminRevision
            let result: SeerrRequestsResult
            let matches: [SeerrRequest]
            switch requestAccess {
            case .unavailable:
                return
            case .personal(let userID):
                result = try await requestService.myRequests(
                    userID: userID, take: allRequestsPageSize, skip: skip, sort: .added
                )
                // Some servers ignore requestedBy. Filter before metadata lookups and
                // count the raw page for pagination, including rows without a verified owner.
                matches = ownRequests(in: result.results, userID: userID).filter { filterMatches($0, filter: filter) }
            case .administrator:
                result = try await requestService.allRequests(
                    filter: server, take: allRequestsPageSize, skip: skip
                )
                matches = applyClientFilter(result.results, for: filter)
            }
            guard generation == allRequestsGeneration, !Task.isCancelled else { return }
            if isLoadingMoreAllRequests && pendingAdminChanges > 0 {
                deferredAdminPage = true
                return
            }
            // A successful mutation can invalidate even a first page fetched by a
            // concurrent refresh. Retry from the corrected offset in this filter.
            guard revision == adminRevision else {
                if isLoadingAllRequests { resetAdminCursor() }
                continue
            }
            if !deletionInRawPage.isEmpty {
                for row in result.results where deletionInRawPage[row.id] != nil {
                    deletionInRawPage[row.id] = true
                }
            }
            allRequestsError = nil
            let additions = matches.filter { seen.insert($0.id).inserted }
            allRequestsSkip += result.results.count
            allRequestsTotal = result.results.isEmpty ? allRequestsSkip : result.pageInfo.results
            if !additions.isEmpty {
                allRequests.append(contentsOf: additions)
                Task { await enrichRequestMetadata(for: additions) }
                return
            }
            if allRequestsSkip >= allRequestsTotal { return }
        }
    }

    func setAllRequestsFilter(_ filter: SeerrRequestFilter) async {
        guard !Task.isCancelled, allRequestsFilter != filter else { return }
        allRequestsFilter = filter
        await loadAllRequests()
    }

    /// Per-filter `pageInfo.results` counts via `take=0` (no array transferred) for the chip badges; failures keep existing values (stale over blanked).
    func refreshAllRequestsCounts() async {
        guard requestAccess == .administrator else { return }
        // No `declined` count: Jellyseerr has no server-side declined filter, so a take=0 count query
        // is unreliable. The chip shows no number rather than a wrong one (deriving it would mean
        // scanning the whole `all` list client-side).
        async let pending  = try? requestService.allRequests(filter: .pending,  take: 0, skip: 0)
        async let approved = try? requestService.allRequests(filter: .approved, take: 0, skip: 0)
        async let all      = try? requestService.allRequests(filter: .all,      take: 0, skip: 0)
        let results = await (pending, approved, all)
        if let p = results.0 { allRequestsCounts[.pending]  = p.pageInfo.results }
        if let a = results.1 { allRequestsCounts[.approved] = a.pageInfo.results }
        if let x = results.2 { allRequestsCounts[.all]      = x.pageInfo.results }
        // Nudge the Catalog tab badge: this runs on queue load and after every admin mutation.
        NotificationCenter.default.post(name: .seerrPendingRequestsShouldRefresh, object: nil)
    }

    // MARK: - Admin mutations

    func approveRequest(_ request: SeerrRequest) async {
        await runAdminMutation(outcome: .approved) {
            try await self.requestService.approveRequest(requestID: request.id)
        }
    }

    func declineRequest(_ request: SeerrRequest) async {
        await runAdminMutation(outcome: .declined) {
            try await self.requestService.declineRequest(requestID: request.id)
        }
    }

    func deleteRequest(_ request: SeerrRequest) async {
        guard requestAccess == .administrator else { return }
        // Optimistic remove; restore on failure so the user can retry.
        guard deletionInRawPage[request.id] == nil else { return }
        pendingAdminChanges += 1
        let generation = allRequestsGeneration
        let removed = allRequests.firstIndex(where: { $0.id == request.id })
        deletionInRawPage[request.id] = removed != nil
        allRequests.removeAll { $0.id == request.id }
        var deleted = false
        do {
            try await requestService.deleteRequest(requestID: request.id)
            deleted = true
        } catch let error as APIError where error.isUnauthorized {
            reinsert(request, at: removed, ifGeneration: generation)
            lastAdminRequestOutcome = .permissionDenied
            // No local permission refresh: the 403 toast is the signal; next session restore reloads activeSeerrUser (AppRouter hides the tab if the revoke sticks).
        } catch let error as APIError where error.isNotFound {
            // Already gone server-side, keep the optimistic remove.
            deleted = true
        } catch {
            reinsert(request, at: removed, ifGeneration: generation)
            if !Task.isCancelled && !(error is CancellationError) {
                lastAdminRequestOutcome = .failed(message: ErrorText.user(for: error))
            }
        }
        let counted = deletionInRawPage.removeValue(forKey: request.id) == true
        if deleted {
            adminRevision &+= 1
            allRequests.removeAll { $0.id == request.id }
            if counted { accountForRemovedServerRow() }
            lastAdminRequestOutcome = .deleted
        }
        await finishAdminChange()
        if deleted { await refreshAllRequestsCounts() }
    }

    /// Seerr paginates by offset. Once a row disappears on the server every later row shifts left.
    private func accountForRemovedServerRow() {
        allRequestsSkip = max(0, allRequestsSkip - 1)
        allRequestsTotal = max(0, allRequestsTotal - 1)
    }

    private func finishAdminChange() async {
        pendingAdminChanges -= 1
        if pendingAdminChanges == 0 && (deferredAdminPage || allRequests.isEmpty) {
            deferredAdminPage = false
            await loadMoreAllRequests()
        }
    }

    /// Puts back only the row a failed delete took out, at its old place. A reload that replaced the
    /// list meanwhile is newer and is left alone; a page appended or another mutation since then is
    /// kept, which assigning the old list would have thrown away (CAT-207, audit review R-CATALOG-6).
    private func reinsert(_ request: SeerrRequest, at index: Int?, ifGeneration generation: Int) {
        guard generation == allRequestsGeneration, let index,
              !allRequests.contains(where: { $0.id == request.id }) else { return }
        allRequests.insert(request, at: min(index, allRequests.count))
    }

    func updateRequest(_ request: SeerrRequest, body: SeerrRequestUpdateBody) async -> SeerrRequest? {
        guard requestAccess == .administrator else { return nil }
        do {
            let updated = try await requestService.updateRequest(
                requestID: request.id,
                body: body
            )
            replaceRequest(updated)
            lastAdminRequestOutcome = .updated
            return updated
        } catch let error as APIError where error.isUnauthorized {
            lastAdminRequestOutcome = .permissionDenied
            // No local permission refresh: the 403 toast is the signal; next session restore reloads activeSeerrUser (AppRouter hides the tab if the revoke sticks).
            return nil
        } catch let error as APIError where error.isNotFound {
            await loadAllRequests()
            return nil
        } catch {
            lastAdminRequestOutcome = .failed(message: ErrorText.user(for: error))
            return nil
        }
    }

    /// Apply the server response only after approval or decline succeeds.
    private func runAdminMutation(
        outcome: AdminRequestOutcome,
        action: @escaping () async throws -> SeerrRequest
    ) async {
        guard requestAccess == .administrator else { return }
        pendingAdminChanges += 1
        var changed = false
        do {
            let updated = try await action()
            adminRevision &+= 1
            if let index = allRequests.firstIndex(where: { $0.id == updated.id }) {
                if filterMatches(updated, filter: allRequestsFilter) {
                    allRequests[index] = updated
                } else {
                    allRequests.remove(at: index)
                    // Declined is a client-side filter. Underlying .all still contains this ID.
                    if serverFilter(for: allRequestsFilter) != .all { accountForRemovedServerRow() }
                }
            }
            lastAdminRequestOutcome = outcome
            changed = true
        } catch let error as APIError where error.isUnauthorized {
            lastAdminRequestOutcome = .permissionDenied
            // No local permission refresh: the 403 toast is the signal; next session restore reloads activeSeerrUser (AppRouter hides the tab if the revoke sticks).
        } catch let error as APIError where error.isNotFound {
            // Stale row (another admin already changed it); silent reload of the current filter drops it.
            await loadAllRequests()
        } catch {
            if !Task.isCancelled && !(error is CancellationError) {
                lastAdminRequestOutcome = .failed(message: ErrorText.user(for: error))
            }
        }
        await finishAdminChange()
        if changed { await refreshAllRequestsCounts() }
    }

    private func replaceRequest(_ updated: SeerrRequest) {
        if let idx = allRequests.firstIndex(where: { $0.id == updated.id }) {
            allRequests[idx] = updated
        }
    }

    private func filterMatches(_ request: SeerrRequest, filter: SeerrRequestFilter) -> Bool {
        switch filter {
        case .all:      return true
        case .pending:  return request.status == .pendingApproval
        case .approved: return request.status == .approved
        case .declined: return request.status == .declined
        }
    }
}
