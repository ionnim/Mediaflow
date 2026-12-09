import Foundation

/// Selector for a Jellyseerr filtered-discover page (genre, network, studio); plumbed through CatalogFilteredGridView's navigation destination to pick the Seerr endpoint and title.
enum CatalogFilter: Hashable, Sendable, Identifiable {
    /// Stable id (the cache key) so the filter can drive a `fullScreenCover(item:)`.
    var id: String { cacheKey }

    case movieGenre(id: Int, name: String)
    case tvGenre(id: Int, name: String)
    case movieStudio(id: Int, name: String)
    case tvNetwork(id: Int, name: String)
    case browse(CatalogBrowseSection)
    /// TMDB watch-providers filter returning both movies and TV; preferred over `.tvNetwork` for cross-medium streamers (Disney+, Netflix, Apple TV+) so the tile doesn't hide movies behind a TV-only network filter.
    case streamingService(tmdbWatchProviderID: Int, name: String, region: String)

    var displayName: String {
        switch self {
        case .browse(let section):
            return String(localized: section.title)
        case .movieGenre(_, let name),
             .tvGenre(_, let name),
             .movieStudio(_, let name),
             .tvNetwork(_, let name),
             .streamingService(_, let name, _):
            return name
        }
    }

    var hasMixedMedia: Bool {
        switch self {
        case .browse(.trending), .streamingService: true
        default: false
        }
    }

    /// Ranked feeds have their own membership and use the original endpoint even when reordered.
    var sortableSources: [SeerrCatalogSource] {
        switch self {
        case .browse(.trending), .browse(.audienceFavoritesTV): []
        case .browse(.hiddenGems): [.init(type: .movie, scope: .hiddenGems)]
        case .browse(.upcomingMovies): [.init(type: .movie, scope: .upcoming)]
        case .browse(.upcomingTV): [.init(type: .tv, scope: .upcoming)]
        case .browse(.popularMovies): [.init(type: .movie)]
        case .browse(.popularTV): [.init(type: .tv)]
        case .movieGenre(let id, _): [.init(type: .movie, scope: .genre(id))]
        case .tvGenre(let id, _): [.init(type: .tv, scope: .genre(id))]
        case .movieStudio(let id, _): [.init(type: .movie, scope: .studio(id))]
        case .tvNetwork(let id, _): [.init(type: .tv, scope: .network(id))]
        case .streamingService(let id, _, let region):
            [.init(type: .movie, scope: .provider(id, region)), .init(type: .tv, scope: .provider(id, region))]
        }
    }

    /// FilterCache key. Region is embedded for streaming services because TMDB watch-providers are region-scoped (Disney+ differs DE vs US), so cached pages must scope to their region.
    var cacheKey: String {
        switch self {
        case .browse(let section): return "catalog-browse-\(section.rawValue)"
        case .movieGenre(let id, _): return FilterCacheKey.Catalog.movieGenre(id: id)
        case .tvGenre(let id, _): return FilterCacheKey.Catalog.tvGenre(id: id)
        case .movieStudio(let id, _): return FilterCacheKey.Catalog.movieStudio(id: id)
        case .tvNetwork(let id, _): return FilterCacheKey.Catalog.tvNetwork(id: id)
        case .streamingService(let id, _, let region):
            return FilterCacheKey.Catalog.streamingService(watchProviderID: id, region: region)
        }
    }
}

struct CatalogBrowseOptions: Equatable {
    enum Availability: CaseIterable, Hashable {
        case all, inLibrary, outsideLibrary

        var title: LocalizedStringResource {
            switch self {
            case .all: "library.filter.all"
            case .inLibrary: "catalog.browse.inLibrary"
            case .outsideLibrary: "catalog.browse.outsideLibrary"
            }
        }

        func includes(_ status: SeerrMediaStatus?) -> Bool {
            let inLibrary = status == .available || status == .partiallyAvailable
            switch self {
            case .all: return true
            case .inLibrary: return inLibrary
            case .outsideLibrary: return !inLibrary
            }
        }
    }

    var sort: LibrarySort?
    var mediaType: SeerrMediaType?
    var availability: Availability = .all

    var narrowsResults: Bool { mediaType != nil || availability != .all }

    func includes(_ item: SeerrMedia, matching query: String) -> Bool {
        guard item.mediaType == .movie || item.mediaType == .tv,
              mediaType == nil || mediaType == item.mediaType,
              availability.includes(item.mediaInfo?.status) else { return false }
        return Self.matches(query, titles: [item.displayTitle, item.originalTitle, item.originalName])
    }

    static func matches(_ query: String, titles: [String?]) -> Bool {
        query.isEmpty || titles.compactMap { $0 }.contains { $0.localizedStandardContains(query) }
    }

    func ordered(_ items: [SeerrMedia]) -> [SeerrMedia] {
        guard let sort else { return items }
        return items.sorted { lhs, rhs in
            switch sort.key {
            case .title:
                let comparison = lhs.displayTitle.localizedStandardCompare(rhs.displayTitle)
                return sort.descending ? comparison == .orderedDescending : comparison == .orderedAscending
            case .releaseDate:
                return comesBefore(Self.premiere(lhs), Self.premiere(rhs), descending: sort.descending)
            case .rating:
                return comesBefore(lhs.voteAverage.flatMap { $0 > 0 ? $0 : nil },
                                   rhs.voteAverage.flatMap { $0 > 0 ? $0 : nil }, descending: sort.descending)
            case .dateAdded, .runtime:
                return false
            }
        }
    }

    private static func premiere(_ item: SeerrMedia) -> String? {
        let value = item.releaseDate ?? item.firstAirDate
        return value?.count == 10 ? value : nil
    }

    private func comesBefore<Value: Comparable>(_ lhs: Value?, _ rhs: Value?, descending: Bool) -> Bool {
        guard let lhs else { return false }
        guard let rhs else { return true }
        return descending ? lhs > rhs : lhs < rhs
    }
}

enum CatalogBrowseSection: String, Hashable, Sendable {
    case trending, hiddenGems, upcomingMovies, audienceFavoritesTV, upcomingTV, popularMovies, popularTV

    var isUpcoming: Bool { self == .upcomingMovies || self == .upcomingTV }

    var title: LocalizedStringResource {
        switch self {
        case .trending: "catalog.section.trending"
        case .hiddenGems: "catalog.mobile.hiddenGems"
        case .upcomingMovies: "catalog.mobile.upcomingMovies"
        case .audienceFavoritesTV: "catalog.mobile.audienceFavoritesTV"
        case .upcomingTV: "catalog.mobile.upcomingTV"
        case .popularMovies: "catalog.section.popularMovies"
        case .popularTV: "catalog.section.popularShows"
        }
    }
}
