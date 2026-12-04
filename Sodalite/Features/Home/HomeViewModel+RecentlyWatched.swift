#if os(iOS) || os(tvOS)
import Foundation

extension HomeViewModel {
    static let watchedCacheKey = "mobile.recentlyWatched"
    static let historyLimit = 10
    static let recommendationCacheKey = "mobile.recommendedMovies"
    static let recommendationLimit = 10

    func recallRecommendedMovies() {
        guard usesHomeHistory else { return }
        recommendedMovies = FilterCache.shared.homeFilterItems(
            filterKey: Self.recommendationCacheKey, identity: feedIdentity
        )
    }

    func loadRecommendedMovies(limit: Int = HomeViewModel.recommendationLimit) async -> [JellyfinItem]? {
        let outcomes = await SourceFanOut.collect(sources, deadline: secondaryDeadline) { source in
            try await source.libraryService.getMovieRecommendations(userID: source.userID, limit: limit)
                .map { group in group.map { $0.stamped(serverID: source.serverID) } }
        }
        let groups = outcomes.compactMap { outcome -> [[JellyfinItem]]? in
            if case .value(let groups) = outcome { return groups }
            return nil
        }
        guard !Task.isCancelled, !groups.isEmpty else { return nil }

        var items: [JellyfinItem] = []
        var seen = Set<String>()
        // Interleave Jellyfin's categories so the first one cannot fill the entire shelf.
        for position in 0..<limit {
            for group in groups.joined() where group.indices.contains(position) {
                let item = group[position]
                guard item.type == .movie, !item.isVirtual, item.userData?.played != true,
                      seen.insert(HomeMerger.dedupeKey(item) ?? item.originKey).inserted else { continue }
                items.append(item)
                if items.count == limit { return items }
            }
        }
        return items
    }

    func recallRecentlyWatched() {
        guard usesHomeHistory else { return }
        recentlyWatched = FilterCache.shared.homeFilterItems(
            filterKey: Self.watchedCacheKey, identity: feedIdentity
        ) ?? []
    }

    var usesHomeHistory: Bool {
        #if os(tvOS)
        surface == .standard
        #else
        surface == .mobileHome
        #endif
    }

    func loadRecentlyWatched(limit: Int = HomeViewModel.historyLimit) async -> [JellyfinItem]? {
        let outcomes = await SourceFanOut.collect(sources, deadline: secondaryDeadline) { source in
            try await Self.completedTitles(source: source, limit: limit)
        }
        let answered = outcomes.compactMap { outcome -> [CompletedTitle]? in
            if case .value(let titles) = outcome { return titles }
            return nil
        }
        guard !Task.isCancelled, !answered.isEmpty else { return nil }

        var seen = Set<String>()
        let newest = answered.joined().sorted { ($0.playedAt ?? "") > ($1.playedAt ?? "") }
        return Array(newest.compactMap { title -> JellyfinItem? in
            let key = HomeMerger.dedupeKey(title.item) ?? title.item.originKey
            return seen.insert(key).inserted ? title.item : nil
        }.prefix(limit))
    }

    private struct CompletedTitle: Sendable {
        let item: JellyfinItem
        let playedAt: String?
    }

    private static func completedTitles(source: HomeSource, limit: Int) async throws -> [CompletedTitle] {
        let library = source.libraryService
        let userID = source.userID
        let movieQuery = historyQuery(type: .movie, limit: limit, fields: JellyfinEndpoint.homeRowFields)
        let episodeQuery = historyQuery(type: .episode, limit: max(80, limit * 2), fields: "")
        async let movies = library.getItems(userID: userID, query: movieQuery)
        async let episodes = library.getItems(userID: userID, query: episodeQuery)
        let films = try await movies.items
        let watchedEpisodes = (try? await episodes.items) ?? []
        var titles = films.filter { $0.userData?.played == true }.map {
            CompletedTitle(item: $0.stamped(serverID: source.serverID), playedAt: $0.userData?.lastPlayedDate)
        }

        // The show itself does not consistently carry the last episode's play date.
        let lastEpisodeBySeries = Dictionary(watchedEpisodes.compactMap { episode -> (String, String)? in
            guard episode.userData?.played == true, let id = episode.seriesId,
                  let date = episode.userData?.lastPlayedDate else { return nil }
            return (id, date)
        }, uniquingKeysWith: max)
        guard !lastEpisodeBySeries.isEmpty else { return titles }

        let seriesQuery = ItemQuery(
            ids: Array(lastEpisodeBySeries.keys), includeItemTypes: [.series], fields: JellyfinEndpoint.homeRowFields
        )
        let shows = (try? await library.getItems(userID: userID, query: seriesQuery).items) ?? []
        titles += shows.filter { $0.userData?.played == true }.map {
            CompletedTitle(item: $0.stamped(serverID: source.serverID), playedAt: lastEpisodeBySeries[$0.id])
        }
        return titles
    }

    private static func historyQuery(type: ItemType, limit: Int, fields: String) -> ItemQuery {
        ItemQuery(includeItemTypes: [type], sortBy: "DatePlayed", sortOrder: "Descending",
                  limit: limit, filters: ["IsPlayed"], fields: fields)
    }
}
#endif
