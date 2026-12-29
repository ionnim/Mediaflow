#if os(iOS) || os(tvOS)
import Foundation

extension HomeViewModel {
    static let watchedCacheKey = "mobile.recentlyWatched"
    static let historyLimit = 10
    static let recommendationCacheKey = "mobile.recommendedMovies"
    static let recommendationLimit = 10

    func recallRecommendedMovies() {
        guard surface == .mobileHome else { return }
        recommendedMovies = FilterCache.shared.homeFilterItems(
            filterKey: Self.recommendationCacheKey, identity: feedIdentity
        )
    }

    func loadRecommendedMovies(limit: Int = HomeViewModel.recommendationLimit,
                               fields: String = JellyfinEndpoint.homeRowFields) async -> [JellyfinItem]? {
        let outcomes = await SourceFanOut.collect(sources, deadline: secondaryDeadline) { source in
            try await source.libraryService.getMovieRecommendations(
                userID: source.userID, parentID: nil, limit: limit, fields: fields
            ).map { group in group.map { $0.stamped(serverID: source.serverID) } }
        }
        let groups = outcomes.compactMap { outcome -> [[JellyfinItem]]? in
            if case .value(let groups) = outcome { return groups }
            return nil
        }
        guard !Task.isCancelled, !groups.isEmpty else { return nil }

        return HomeMerger.recommendations(groups.flatMap { $0 }, limit: limit)
    }

    func recallRecentlyWatched() {
        guard surface == .mobileHome else { return }
        recentlyWatched = FilterCache.shared.homeFilterItems(
            filterKey: Self.watchedCacheKey, identity: feedIdentity
        ) ?? []
    }

    func loadRecentlyWatched(limit: Int = HomeViewModel.historyLimit, live: Bool = false) async -> [JellyfinItem]? {
        let answers = await historyResponses(limit: limit, live: live)
        guard !Task.isCancelled, !answers.isEmpty, !live || answers.count == sources.count else { return nil }
        return mergedHistory(answers, limit: limit)
    }

    func historyResponses(limit: Int = HomeViewModel.historyLimit, source: HomeSource? = nil, live: Bool = false) async -> [String: [CompletedTitle]] {
        let candidates = source.map { [$0] } ?? sources
        let outcomes = await SourceFanOut.collect(candidates, deadline: secondaryDeadline, limitActive: live) { source in
            try await self.completedTitles(source: source, limit: limit, requireComplete: live)
        }
        var result: [String: [CompletedTitle]] = [:]
        for (server, outcome) in zip(candidates, outcomes) {
            if case .value(let titles) = outcome { result[server.serverID] = titles }
        }
        return result
    }

    func installHistory(_ answers: [String: [CompletedTitle]]) {
        guard !answers.isEmpty else { return }
        playbackHistory.merge(answers) { _, latest in latest }
        for item in recentlyWatched where playbackHistory[item.serverID ?? serverID] == nil {
            let origin = item.serverID ?? serverID
            playbackHistory[origin] = recentlyWatched.filter { ($0.serverID ?? serverID) == origin }
                .map { CompletedTitle(item: $0, playedAt: $0.userData?.lastPlayedDate) }
        }
        let items = mergedHistory(playbackHistory, limit: Self.historyLimit)
        guard recentlyWatched != items else { return }
        recentlyWatched = items
        FilterCache.shared.setHomeFilterItems(items, filterKey: Self.watchedCacheKey, identity: feedIdentity)
    }

    private func mergedHistory(_ answers: [String: [CompletedTitle]], limit: Int) -> [JellyfinItem] {
        let answered = sources.compactMap { answers[$0.serverID] }
        var seen = Set<String>()
        let newest = answered.joined().sorted { ($0.playedAt ?? "") > ($1.playedAt ?? "") }
        return Array(newest.compactMap { title -> JellyfinItem? in
            let key = HomeMerger.dedupeKey(title.item) ?? title.item.originKey
            return seen.insert(key).inserted ? title.item : nil
        }.prefix(limit))
    }

    struct CompletedTitle: Sendable {
        let item: JellyfinItem
        let playedAt: String?
    }

    private func completedTitles(source: HomeSource, limit: Int, requireComplete: Bool) async throws -> [CompletedTitle] {
        let library = source.libraryService
        let userID = source.userID
        let movieQuery = Self.historyQuery(type: .movie, limit: limit, fields: JellyfinEndpoint.homeRowFields)
        async let movies = library.getItems(userID: userID, query: movieQuery)
        async let episodes = lastEpisodeDates(source: source, limit: limit)
        let films = try await movies.items
        let lastEpisodeBySeries: [String: String]
        do {
            lastEpisodeBySeries = try await episodes
        } catch where !requireComplete {
            lastEpisodeBySeries = [:]
        }
        var titles = films.filter { $0.userData?.played == true && ($0.userData?.playCount != 0 || $0.userData?.lastPlayedDate != nil) }.map {
            CompletedTitle(item: $0.stamped(serverID: source.serverID), playedAt: $0.userData?.lastPlayedDate)
        }

        // The show itself does not consistently carry the last episode's play date.
        guard !lastEpisodeBySeries.isEmpty else { return titles }

        let seriesQuery = ItemQuery(
            ids: Array(lastEpisodeBySeries.keys), includeItemTypes: [.series], fields: JellyfinEndpoint.homeRowFields,
            bypassesResponseCache: true
        )
        let shows: [JellyfinItem]
        do {
            shows = try await library.getItems(userID: userID, query: seriesQuery).items
        } catch where !requireComplete {
            return titles
        }
        titles += shows.filter { $0.userData?.played == true }.map {
            CompletedTitle(item: $0.stamped(serverID: source.serverID), playedAt: lastEpisodeBySeries[$0.id])
        }
        return titles
    }

    private static func historyQuery(type: ItemType, limit: Int, fields: String) -> ItemQuery {
        ItemQuery(includeItemTypes: [type], sortBy: "DatePlayed", sortOrder: "Descending",
                  limit: limit, filters: ["IsPlayed"], fields: fields, bypassesResponseCache: true)
    }
}
#endif
