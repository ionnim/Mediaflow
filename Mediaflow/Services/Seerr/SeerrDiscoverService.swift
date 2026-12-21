import Foundation

extension Notification.Name {
    static let seerrWatchlistDidChange = Self("seerrWatchlistDidChange")
}

protocol SeerrDiscoverServiceProtocol: Sendable {
    func trending(page: Int) async throws -> SeerrDiscoverResult
    func popularMovies(page: Int) async throws -> SeerrDiscoverResult
    func popularTV(page: Int) async throws -> SeerrDiscoverResult
    func upcomingMovies(page: Int, language: String?) async throws -> SeerrDiscoverResult
    func upcomingTV(page: Int) async throws -> SeerrDiscoverResult
    func moviesByGenre(genreID: Int, page: Int) async throws -> SeerrDiscoverResult
    func tvByGenre(genreID: Int, page: Int) async throws -> SeerrDiscoverResult
    func moviesByStudio(studioID: Int, page: Int) async throws -> SeerrDiscoverResult
    func tvByNetwork(networkID: Int, page: Int) async throws -> SeerrDiscoverResult
    func moviesByWatchProvider(providerID: Int, region: String, page: Int) async throws -> SeerrDiscoverResult
    func tvByWatchProvider(providerID: Int, region: String, page: Int) async throws -> SeerrDiscoverResult
    func movieGenres() async throws -> [SeerrGenreSlide]
    func tvGenres() async throws -> [SeerrGenreSlide]
    func browse(_ section: CatalogBrowseSection, page: Int) async throws -> SeerrDiscoverResult
    func sortedPage(source: SeerrCatalogSource, sort: LibrarySort, page: Int) async throws -> SeerrDiscoverResult
    func watchlist(page: Int) async throws -> SeerrWatchlistPage
    func setWatchlisted(_ media: SeerrMedia, saved: Bool) async throws
}

extension SeerrDiscoverServiceProtocol {
    func upcomingMovies(page: Int) async throws -> SeerrDiscoverResult {
        try await upcomingMovies(page: page, language: nil)
    }

    /// Fans out the first `pageCount` pages of both movie + TV watch-provider endpoints for `(providerID, region)` into one TMDB-id set; shared by every smart streaming-provider tile. Per-call errors are swallowed (empty union contribution) so one failed page doesn't poison the resolve; "failed" vs "really empty" is indistinguishable and fine here.
    ///
    /// Keys carry the same `"movie-\(id)"` / `"tv-\(id)"` prefix as `SeerrMedia.stableKey`: TMDB
    /// reuses numeric ids across the movie and tv namespaces, so a bare `Int` union let a library
    /// movie collide with an unrelated show's id (Audit 2026-09-25 BROWSE-5).
    func collectWatchProviderTmdbIDs(
        providerID: Int,
        region: String,
        pageCount: Int = 5
    ) async -> Set<String> {
        await withTaskGroup(of: Set<String>.self) { group in
            for page in 1...pageCount {
                group.addTask {
                    let movies = (try? await self.moviesByWatchProvider(
                        providerID: providerID, region: region, page: page
                    ))?.results.map { ProviderMatchMerging.tmdbKey(type: .movie, tmdbID: $0.id) } ?? []
                    let tv = (try? await self.tvByWatchProvider(
                        providerID: providerID, region: region, page: page
                    ))?.results.map { ProviderMatchMerging.tmdbKey(type: .series, tmdbID: $0.id) } ?? []
                    return Set(movies + tv)
                }
            }
            var union: Set<String> = []
            for await ids in group { union.formUnion(ids) }
            return union
        }
    }
}

@MainActor
final class SeerrDiscoverService: SeerrDiscoverServiceProtocol {
    private let client: SeerrClient

    init(client: SeerrClient) {
        self.client = client
    }

    func browse(_ section: CatalogBrowseSection, page: Int) async throws -> SeerrDiscoverResult {
        let endpoint: SeerrEndpoint
        switch section {
        case .trending: endpoint = .discoverTrending(page: page)
        case .hiddenGems: endpoint = .discoverHiddenGems(page: page)
        case .upcomingMovies: return try await upcomingMovies(page: page)
        case .audienceFavoritesTV: endpoint = .discoverAudienceFavoritesTV(page: page)
        case .upcomingTV: return try await upcomingTV(page: page)
        case .popularMovies: endpoint = .discoverMovies(page: page)
        case .popularTV: endpoint = .discoverTV(page: page)
        }
        return try await client.request(endpoint: endpoint, responseType: SeerrDiscoverResult.self)
    }

    func sortedPage(source: SeerrCatalogSource, sort: LibrarySort, page: Int) async throws -> SeerrDiscoverResult {
        try await client.request(endpoint: SeerrEndpoint.discoverSorted(source: source, sort: sort, page: page),
                                 responseType: SeerrDiscoverResult.self)
    }

    func watchlist(page: Int) async throws -> SeerrWatchlistPage {
        try await client.request(endpoint: SeerrEndpoint.discoverWatchlist(page: page),
                                 responseType: SeerrWatchlistPage.self)
    }

    func setWatchlisted(_ media: SeerrMedia, saved: Bool) async throws {
        let endpoint: SeerrEndpoint = saved
            ? .addToWatchlist(body: SeerrWatchlistBody(tmdbId: media.id, mediaType: media.mediaType,
                                                      title: media.displayTitle))
            : .removeFromWatchlist(tmdbID: media.id, mediaType: media.mediaType)
        let generation = client.sessionGeneration
        let server = client.serverID
        try await client.request(endpoint: endpoint, sessionIsCurrent: { [client] in
            client.sessionGeneration == generation && client.serverID == server
        })
    }

    func trending(page: Int = 1) async throws -> SeerrDiscoverResult {
        try await client.request(
            endpoint: SeerrEndpoint.discoverTrending(page: page),
            responseType: SeerrDiscoverResult.self
        )
    }

    func popularMovies(page: Int = 1) async throws -> SeerrDiscoverResult {
        try await client.request(
            endpoint: SeerrEndpoint.discoverMovies(page: page),
            responseType: SeerrDiscoverResult.self
        )
    }

    func popularTV(page: Int = 1) async throws -> SeerrDiscoverResult {
        try await client.request(
            endpoint: SeerrEndpoint.discoverTV(page: page),
            responseType: SeerrDiscoverResult.self
        )
    }

    func upcomingMovies(page: Int = 1, language: String? = nil) async throws -> SeerrDiscoverResult {
        let endpoint = SeerrEndpoint.discoverUpcomingMovies(page: page, language: language)
        // The general discovery route treats its language parameter as an original-language filter.
        if language != nil { return try await client.request(endpoint: endpoint, responseType: SeerrDiscoverResult.self) }
        let date = SeerrCatalogSource.premiereFloor
        return try await upcomingPage(endpoint, page: page, fallback: .discoverMovies(page: page, primaryReleaseDateGte: date))
    }

    func upcomingTV(page: Int = 1) async throws -> SeerrDiscoverResult {
        try await upcomingPage(.discoverUpcomingTV(page: page), page: page,
                               fallback: .discoverTV(page: page, firstAirDateGte: SeerrCatalogSource.premiereFloor))
    }

    private func upcomingPage(_ endpoint: SeerrEndpoint, page: Int, fallback: SeerrEndpoint) async throws -> SeerrDiscoverResult {
        do {
            return try await fetchUpcomingPage(endpoint, page: page, fallback: fallback)
        } catch let error as APIError where page == 1 && error.isTransientUpcomingFailure {
            // The first page may be opened while Seerr or its upstream is recovering.
            try await Task.sleep(for: .milliseconds(500))
            return try await fetchUpcomingPage(endpoint, page: page, fallback: fallback)
        }
    }

    private func fetchUpcomingPage(_ endpoint: SeerrEndpoint, page: Int, fallback: SeerrEndpoint) async throws -> SeerrDiscoverResult {
        let result: SeerrDiscoverResult
        do {
            result = try await client.request(endpoint: endpoint, responseType: SeerrDiscoverResult.self)
        } catch let error as APIError where error.usesUpcomingFallback {
            try Task.checkCancellation()
            return try await client.request(endpoint: fallback, responseType: SeerrDiscoverResult.self)
        }
        guard page == 1, result.results.isEmpty else { return result }
        do {
            let alternative = try await client.request(endpoint: fallback, responseType: SeerrDiscoverResult.self)
            try Task.checkCancellation()
            return alternative
        } catch let error as APIError where error.usesUpcomingFallback {
            try Task.checkCancellation()
            if error.isTransientUpcomingFailure { throw error }
            return result
        }
    }

    func moviesByGenre(genreID: Int, page: Int = 1) async throws -> SeerrDiscoverResult {
        try await client.request(
            endpoint: SeerrEndpoint.discoverMoviesByGenre(genreID: genreID, page: page),
            responseType: SeerrDiscoverResult.self
        )
    }

    func tvByGenre(genreID: Int, page: Int = 1) async throws -> SeerrDiscoverResult {
        try await client.request(
            endpoint: SeerrEndpoint.discoverTVByGenre(genreID: genreID, page: page),
            responseType: SeerrDiscoverResult.self
        )
    }

    func moviesByStudio(studioID: Int, page: Int = 1) async throws -> SeerrDiscoverResult {
        try await client.request(
            endpoint: SeerrEndpoint.discoverMoviesByStudio(studioID: studioID, page: page),
            responseType: SeerrDiscoverResult.self
        )
    }

    func tvByNetwork(networkID: Int, page: Int = 1) async throws -> SeerrDiscoverResult {
        try await client.request(
            endpoint: SeerrEndpoint.discoverTVByNetwork(networkID: networkID, page: page),
            responseType: SeerrDiscoverResult.self
        )
    }

    func moviesByWatchProvider(providerID: Int, region: String, page: Int = 1) async throws -> SeerrDiscoverResult {
        try await client.request(
            endpoint: SeerrEndpoint.discoverMoviesByWatchProvider(providerID: providerID, region: region, page: page),
            responseType: SeerrDiscoverResult.self
        )
    }

    func tvByWatchProvider(providerID: Int, region: String, page: Int = 1) async throws -> SeerrDiscoverResult {
        try await client.request(
            endpoint: SeerrEndpoint.discoverTVByWatchProvider(providerID: providerID, region: region, page: page),
            responseType: SeerrDiscoverResult.self
        )
    }

    func movieGenres() async throws -> [SeerrGenreSlide] {
        try await client.request(
            endpoint: SeerrEndpoint.genresMovie,
            responseType: [SeerrGenreSlide].self
        )
    }

    func tvGenres() async throws -> [SeerrGenreSlide] {
        try await client.request(
            endpoint: SeerrEndpoint.genresTV,
            responseType: [SeerrGenreSlide].self
        )
    }
}

private extension APIError {
    var usesUpcomingFallback: Bool {
        if case .decodingError = self { return true }
        return isNotFound || isTransientUpcomingFailure
    }

    var isTransientUpcomingFailure: Bool {
        switch self {
        case .timeout, .serverUnreachable, .invalidResponse:
            true
        case .networkError(let error):
            (error as? URLError)?.code == .networkConnectionLost
        case .httpError(let status, _):
            status == 304 || status == 408 || (500...599).contains(status)
        default:
            false
        }
    }
}
