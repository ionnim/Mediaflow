#if os(iOS)
import Foundation
import FoundationModels

struct MobileMovieRecommendations {
    let profile: ProfileKey
    let library: JellyfinLibraryServiceProtocol

    private static let historyFields = "Genres,Tags,ProviderIds"
    private static let candidateFields = JellyfinEndpoint.homeRowFields + ",Genres,Tags"
    private static let candidateLimit = 12
    private static let reviewLimit = 8

    struct Signal {
        let item: JellyfinItem
        let watchRank: Int?
        let isFavorite: Bool
        let rating: Double?

        var weight: Double {
            let watchWeight: Double = watchRank.map { $0 < 10 ? 2 : 1 } ?? 0
            return watchWeight + (isFavorite ? 3 : 0) + (rating.map { ($0 - 6) * 1.5 } ?? 0)
        }
    }

    func load(reviews: JellyfinEnhancedReviewsService, cachedReviews: FilterCache.ReviewRatingsEntry?) async throws -> [JellyfinItem] {
        async let recentMovies = try? items(for: Self.historyQuery(.movie, limit: 32, fields: Self.historyFields))
        async let recentEpisodes = try? items(for: Self.historyQuery(.episode, limit: 60, fields: ""))
        async let favoriteTitles = try? items(for: ItemQuery(
            includeItemTypes: [.movie, .series], sortBy: "DatePlayed", sortOrder: "Descending", limit: 24,
            enableTotalRecordCount: false, isFavorite: true, fields: Self.historyFields
        ))
        async let newestMovies = items(for: Self.candidatesQuery(sortBy: "DateCreated"))
        async let reviewRatings = Self.reviewRatings(using: reviews, cached: cachedReviews)

        let newest = try await newestMovies
        let watchedMovies = (await recentMovies ?? []).filter { $0.userData?.played == true }
        let watchedEpisodes = await recentEpisodes ?? []
        let favorites = (await favoriteTitles ?? []).filter { $0.userData?.isFavorite == true }
        let ratings = await reviewRatings
        try Task.checkCancellation()

        var seriesSeen = Set<String>()
        let watchedSeriesIDs = Array(watchedEpisodes.compactMap { episode -> String? in
            guard episode.userData?.played == true, let id = episode.seriesId,
                  seriesSeen.insert(id).inserted else { return nil }
            return id
        }.prefix(12))
        let ids = Set(watchedSeriesIDs + ratings.map(\.id)).sorted()
        let extraTitles = ids.isEmpty ? [] : (try? await items(for: ItemQuery(
            ids: ids, includeItemTypes: [.movie, .series], enableTotalRecordCount: false, fields: Self.historyFields
        ))) ?? []
        try Task.checkCancellation()

        let extraByID = Dictionary(extraTitles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let watchedSeries = watchedSeriesIDs.compactMap { extraByID[$0] }
        let ratedTitles = ratings.compactMap { extraByID[$0.id] }
        let watchedRanks = Dictionary((watchedMovies + watchedSeries).enumerated().map { ($0.element.id, $0.offset) },
                                      uniquingKeysWith: min)
        let favoriteIDs = Set(favorites.map(\.id))
        let scores = Dictionary(ratings.map { ($0.key, $0.score) }, uniquingKeysWith: { first, _ in first })
        var titleIDs = Set<String>()
        let signals = (watchedMovies + watchedSeries + favorites + ratedTitles).compactMap { item -> Signal? in
            guard titleIDs.insert(item.id).inserted else { return nil }
            let score = JellyfinEnhancedReviewKey(item).flatMap { scores[$0] } ?? item.userData?.rating
            return Signal(item: item, watchRank: watchedRanks[item.id],
                          isFavorite: favoriteIDs.contains(item.id) || item.userData?.isFavorite == true,
                          rating: score.flatMap { (0...10).contains($0) ? $0 : nil })
        }

        let weights = Self.genreWeights(for: signals)
        let preferredGenres = weights.filter { $0.value > 0 }.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.prefix(4).map(\.key)
        let genreNames = preferredGenres.flatMap { [$0, GenreFilter.displayName($0, russian: true)] }
        let matching = (try? await items(for: Self.candidatesQuery(sortBy: "CommunityRating", genres: genreNames))) ?? []
        try Task.checkCancellation()

        let ranked = Self.rankedMovies(newest + matching, weights: weights, watched: watchedMovies)
        let shortlist = Array(ranked.prefix(Self.candidateLimit))
        let selected = await Self.chooseWithApple(candidates: shortlist, signals: signals)
        try Task.checkCancellation()
        if !shortlist.isEmpty {
            LogTap.shared.note("[HomeAssistant] \(selected == nil ? "metadata" : "Foundation Models"), candidates=\(shortlist.count)")
        }
        return Array(Self.prioritize(selected, in: shortlist).prefix(8))
    }

    private func items(for query: ItemQuery) async throws -> [JellyfinItem] {
        try Task.checkCancellation()
        let response = try await library.getItems(userID: profile.userID, query: query)
        return response.items.compactMap { item in
            guard item.serverID == nil || item.serverID == profile.serverID else { return nil }
            return item.stamped(serverID: profile.serverID)
        }
    }

    private static func historyQuery(_ type: ItemType, limit: Int, fields: String) -> ItemQuery {
        ItemQuery(includeItemTypes: [type], sortBy: "DatePlayed", sortOrder: "Descending", limit: limit,
                  enableTotalRecordCount: false, filters: ["IsPlayed"], fields: fields)
    }

    private static func candidatesQuery(sortBy: String, genres: [String] = []) -> ItemQuery {
        ItemQuery(includeItemTypes: [.movie], sortBy: sortBy, sortOrder: "Descending", limit: 60,
                  enableTotalRecordCount: false, genres: genres.isEmpty ? nil : genres, filters: ["IsUnplayed"],
                  fields: candidateFields)
    }

    private static func reviewRatings(using service: JellyfinEnhancedReviewsService,
                                      cached: FilterCache.ReviewRatingsEntry?) async -> [JellyfinEnhancedPersonalRating] {
        if let cached, cached.isFresh { return Array((cached.ratings ?? []).prefix(reviewLimit)) }
        let recent = await Deadline.race(.seconds(2)) { @MainActor in
            try? await service.recentPersonalRatings(limit: reviewLimit)
        } ?? nil
        return Array((recent ?? cached?.ratings ?? []).prefix(reviewLimit))
    }

    // Both rankers use the same known genres. The prompt never receives arbitrary library text.
    private static let englishGenres = Dictionary(uniqueKeysWithValues: GenreFilter.primary
        .union(GenreFilter.TaggedGenre.allCases.map(\.englishName))
        .map { (GenreFilter.displayName($0, russian: true), $0) })

    private static func genres(for item: JellyfinItem) -> [String] {
        GenreFilter.displayNames(item.genres ?? [], tags: item.tags, russian: true)
            .compactMap { englishGenres[$0] }.sorted()
    }

    static func genreWeights(for signals: [Signal]) -> [String: Double] {
        var weights: [String: Double] = [:]
        for signal in signals {
            let names = genres(for: signal.item)
            let weight = signal.weight / Double(max(1, names.count))
            for name in names { weights[name, default: 0] += weight }
        }
        return weights
    }

    static func rankedMovies(_ candidates: [JellyfinItem], weights: [String: Double], watched: [JellyfinItem]) -> [JellyfinItem] {
        var seen = Set(watched.flatMap(movieKeys))
        let eligible = candidates.filter { item in
            item.type == .movie && !item.isVirtual && item.userData?.played == false
                && (item.userData?.playbackPositionTicks ?? 0) == 0 && (item.userData?.playedPercentage ?? 0) == 0
        }
        let ranked = eligible.map { item in
            let match = genres(for: item).reduce(0.0) { $0 + weights[$1, default: 0] }
            let favorite: Double = item.userData?.isFavorite == true ? 2 : 0
            let quality = item.communityRating.flatMap { (0...10).contains($0) ? $0 : nil } ?? 0
            return (item, score: match + favorite + quality / 10)
        }.sorted { $0.score > $1.score }
        return ranked.compactMap { item, _ in
            let keys = movieKeys(item)
            guard seen.isDisjoint(with: keys) else { return nil }
            seen.formUnion(keys)
            return item
        }
    }

    private static func movieKeys(_ item: JellyfinItem) -> [String] {
        [item.originKey] + [item.tmdbID.map { "tmdb:\($0)" }, item.imdbID.map { "imdb:\($0.lowercased())" },
                            item.tvdbID.map { "tvdb:\($0)" }].compactMap { $0 }
    }

    static func prioritize(_ number: Int?, in candidates: [JellyfinItem]) -> [JellyfinItem] {
        guard let number, number > 0, number <= candidates.count else { return candidates }
        var ordered = candidates
        let selected = ordered.remove(at: number - 1)
        ordered.insert(selected, at: 0)
        return ordered
    }

    @Generable
    fileprivate struct Choice {
        @Guide(description: "The numeric ID of one movie in the candidate list.")
        let candidateID: Int
    }

    private static func chooseWithApple(candidates: [JellyfinItem], signals: [Signal]) async -> Int? {
        let evidence = signals.filter { !genres(for: $0.item).isEmpty }
            .sorted { abs($0.weight) > abs($1.weight) }.prefix(16)
        guard candidates.count > 1, !evidence.isEmpty else { return nil }
        let model = SystemLanguageModel.default
        guard model.availability == .available, model.supportsLocale(Locale(identifier: "en-US")) else { return nil }

        let history = evidence.map { signal in
            let rating = signal.rating.map { String($0) } ?? "unrated"
            return "\(movieFeatures(signal.item)); watched=\(signal.watchRank != nil); favorite=\(signal.isFavorite); personal rating=\(rating)"
        }.joined(separator: "\n")
        let movies = candidates.enumerated().map { index, item in
            "ID \(index + 1): \(movieFeatures(item)); favorite=\(item.userData?.isFavorite == true)"
        }.joined(separator: "\n")
        let prompt = "Viewer history and preferences (personal ratings are out of 10):\n\(history)\n\nMovie candidates:\n\(movies)"
        let choice = await Deadline.race(.seconds(5)) { @MainActor in
            let session = LanguageModelSession(model: model, instructions: """
                Pick one movie for this viewer using their watched genres, favorites and personal ratings.
                Favor similar movies to highly rated and favorite titles and avoid genres the viewer rates poorly.
                Return only a candidate ID from the supplied list in the requested structure.
                """)
            return try? await session.respond(to: prompt, generating: Choice.self,
                                              options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 48))
                .content.candidateID
        } ?? nil
        return choice.flatMap { $0 > 0 && $0 <= candidates.count ? $0 : nil }
    }

    private static func movieFeatures(_ item: JellyfinItem) -> String {
        let names = genres(for: item).joined(separator: ", ")
        let year = item.productionYear.map { String($0) } ?? "unknown"
        let length = item.runTimeTicks.map { "\($0 / 600_000_000) min" } ?? "unknown"
        return "\(item.type.rawValue); genres=\(names); year=\(year); runtime=\(length)"
    }
}

extension DependencyContainer {
    func mobileMovieSuggestions(for profile: ProfileKey) async throws -> [JellyfinItem] {
        let ref = ProfileRef(serverID: profile.serverID, userID: profile.userID)
        guard isActiveProfile(ref) else { throw CancellationError() }
        let client = boundJellyfinClient()
        guard let token = client.accessToken, !token.isEmpty else { throw APIError.unauthorized(message: nil) }
        let reviews = JellyfinEnhancedReviewsService(client: client, viewerID: profile.userID) { [weak self] in
            self?.isActiveProfile(ref) == true && self?.jellyfinClient.accessToken == token
        }
        let cachedReviews = sessionRegistry.active.cachedReviewRatings(for: profile)
        let recommendations = MobileMovieRecommendations(profile: profile, library: JellyfinLibraryService(client: client))
        let results = try await recommendations.load(reviews: reviews, cachedReviews: cachedReviews)
        guard isActiveProfile(ref), jellyfinClient.accessToken == token else { throw CancellationError() }
        return results
    }
}
#endif
