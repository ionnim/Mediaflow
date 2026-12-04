#if os(iOS)
import Foundation
import FoundationModels
import MediaflowAI
import os

struct MobileMovieRecommendations {
    let profile: ProfileKey
    let library: JellyfinLibraryServiceProtocol

    private static let historyFields = "Genres,Tags,ProviderIds"
    private static let candidateFields = JellyfinEndpoint.homeRowFields + ",Genres,Tags"
    private static let candidateLimit = 12
    private static let cardLimit = 8
    private static let reviewLimit = 8

    struct Signal {
        let item: JellyfinItem
        let watchRank: Int?
        let isFavorite: Bool
        let rating: Double?
        var reaction: AssistantReaction? = nil

        var weight: Double {
            if let reaction { return reaction == .like ? 12 : -12 }
            let watchWeight: Double = watchRank.map { $0 < 10 ? 2 : 1 } ?? 0
            return watchWeight + (isFavorite ? 3 : 0) + (rating.map { ($0 - 6) * 1.5 } ?? 0)
        }
    }

    struct Feedback {
        let item: JellyfinItem
        let reaction: AssistantReaction
    }

    enum Engine {
        case automatic
        case local(AssistantModel, URL?)

        var includesDescriptions: Bool {
            if case .local = self { return true }
            return false
        }

        var provider: ModelProvider {
            switch self {
            case .automatic: .apple
            case .local(let model, _): .local(model)
            }
        }
    }

    enum ModelProvider: Equatable {
        case apple, local(AssistantModel)

        var name: String {
            switch self {
            case .apple: "Apple Intelligence"
            case .local(let model): "\(model.asset.name) · \(model.asset.format)"
            }
        }

        var logName: String {
            switch self {
            case .apple: "Foundation Models"
            case .local(let model): "local \(model.rawValue)"
            }
        }
    }

    nonisolated enum Fallback: String, Sendable {
        case fewCandidates, noSignals, appleUnavailable, missingWeights, lowMemory, noChoice, engineError, timedOut
    }

    nonisolated enum ModelOutcome: Sendable {
        case selected(Int)
        case fallback(Fallback)
    }

    struct ModelInput {
        let candidates: Int
        let history: Int
        let watched: Int
        let favorites: Int
        let rated: Int
        let reactions: Int

        init(candidates: Int, evidence: [Signal]) {
            self.candidates = candidates
            history = evidence.count
            watched = evidence.count { $0.watchRank != nil }
            favorites = evidence.count { $0.isFavorite }
            rated = evidence.count { $0.rating != nil }
            reactions = evidence.count { $0.reaction != nil }
        }
    }

    struct ModelReport {
        let provider: ModelProvider
        let outcome: ModelOutcome
        var input: ModelInput? = nil

        var selection: Int? {
            if case .selected(let position) = outcome { return position }
            return nil
        }
    }

    struct Batch {
        let items: [JellyfinItem]
        let candidateCount: Int
        let jellyfinCandidateCount: Int
        let model: ModelReport
        let elapsed: Duration

        init(candidates: [JellyfinItem], jellyfinIDs: Set<String>, model: ModelReport, elapsed: Duration) {
            items = Array(MobileMovieRecommendations.prioritize(model.selection, in: candidates)
                .prefix(MobileMovieRecommendations.cardLimit))
            candidateCount = candidates.count
            jellyfinCandidateCount = candidates.count { jellyfinIDs.contains($0.id) }
            self.model = model
            self.elapsed = elapsed
        }

        func modelUsed(forCardAt index: Int) -> ModelProvider? {
            guard index == 0, items.indices.contains(index), model.selection != nil else { return nil }
            return model.provider
        }

        var elapsedMilliseconds: Int64 {
            let (seconds, attoseconds) = elapsed.components
            return seconds * 1_000 + attoseconds / 1_000_000_000_000_000
        }
    }

    func load(session: ServerSession,
              engine: Engine = .automatic, jellyfinRecommendations: [JellyfinItem] = [],
              feedback: [Feedback] = []) async throws -> Batch {
        let start = ContinuousClock.now
        let historyFields = Self.historyFields + (engine.includesDescriptions ? ",Overview" : "")
        let candidateFields = Self.candidateFields + (engine.includesDescriptions ? ",Overview" : "")
        let suggestedIDs: [String]
        if case .local(.embedding, .some) = engine {
            suggestedIDs = Array(jellyfinRecommendations.lazy.filter { $0.serverID == profile.serverID }.prefix(16).map(\.id))
        } else {
            suggestedIDs = []
        }
        async let recentMovies = try? items(for: Self.historyQuery(.movie, limit: 32, fields: historyFields))
        async let recentEpisodes = try? items(for: Self.historyQuery(.episode, limit: 60, fields: ""))
        async let favoriteTitles = try? items(for: ItemQuery(
            includeItemTypes: [.movie, .series], sortBy: "DatePlayed", sortOrder: "Descending", limit: 24,
            enableTotalRecordCount: false, isFavorite: true, fields: historyFields
        ))
        async let newestMovies = items(for: Self.candidatesQuery(sortBy: "DateCreated", fields: candidateFields))
        async let suggestedMovies = loadSuggestedMovies(ids: suggestedIDs, fields: candidateFields)
        async let reviewRatings = Self.reviewRatings(for: profile, session: session)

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
            ids: ids, includeItemTypes: [.movie, .series], enableTotalRecordCount: false, fields: historyFields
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
        let history = (watchedMovies + watchedSeries + favorites + ratedTitles).compactMap { item -> Signal? in
            guard titleIDs.insert(item.id).inserted else { return nil }
            let score = JellyfinEnhancedReviewKey(item).flatMap { scores[$0] } ?? item.userData?.rating
            return Signal(item: item, watchRank: watchedRanks[item.id],
                          isFavorite: favoriteIDs.contains(item.id) || item.userData?.isFavorite == true,
                          rating: score.flatMap { (0...10).contains($0) ? $0 : nil })
        }

        let currentFeedback = feedback.filter { $0.item.serverID == profile.serverID }
        let signals = Self.applying(currentFeedback, to: history)
        let weights = Self.genreWeights(for: signals)
        let preferredGenres = weights.filter { $0.value > 0 }.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.prefix(4).map(\.key)
        let genreNames = preferredGenres.flatMap { [$0, GenreFilter.displayName($0, russian: true)] }
        let matching = (try? await items(for: Self.candidatesQuery(sortBy: "CommunityRating", genres: genreNames,
                                                                  fields: candidateFields))) ?? []
        try Task.checkCancellation()

        let suggested = await suggestedMovies
        let recommendedIDs = Set(suggestedIDs)
        let disliked = currentFeedback.filter { $0.reaction == .dislike }.map(\.item)
        let ranked = Self.rankedMovies(suggested + newest + matching, weights: weights, watched: watchedMovies,
                                       suggestedIDs: recommendedIDs, disliked: disliked)
        let shortlist = Array(ranked.prefix(Self.candidateLimit))
        let report = await Self.choose(engine: engine, candidates: shortlist, signals: signals)
        try Task.checkCancellation()
        let batch = Batch(candidates: shortlist, jellyfinIDs: recommendedIDs, model: report,
                          elapsed: start.duration(to: .now))
        let source = report.selection == nil ? "metadata" : report.provider.logName
        let fallback = if case .fallback(let reason) = report.outcome { ", reason=\(reason.rawValue)" } else { "" }
        LogTap.shared.note("[HomeAssistant] \(source), candidates=\(batch.candidateCount), modelInput=\(report.input?.candidates ?? 0), cards=\(batch.items.count), elapsedMs=\(batch.elapsedMilliseconds)\(fallback)")
        return batch
    }

    private func items(for query: ItemQuery) async throws -> [JellyfinItem] {
        try Task.checkCancellation()
        let response = try await library.getItems(userID: profile.userID, query: query)
        return response.items.compactMap { item in
            guard item.serverID == nil || item.serverID == profile.serverID else { return nil }
            return item.stamped(serverID: profile.serverID)
        }
    }

    private func loadSuggestedMovies(ids: [String], fields: String) async -> [JellyfinItem] {
        guard !ids.isEmpty else { return [] }
        // The Home rail may be cached, and recommendations omit some metadata. Fetch current user data once.
        return (try? await items(for: ItemQuery(ids: ids, includeItemTypes: [.movie], enableTotalRecordCount: false,
                                               filters: ["IsUnplayed"], fields: fields))) ?? []
    }

    private static func historyQuery(_ type: ItemType, limit: Int, fields: String) -> ItemQuery {
        ItemQuery(includeItemTypes: [type], sortBy: "DatePlayed", sortOrder: "Descending", limit: limit,
                  enableTotalRecordCount: false, filters: ["IsPlayed"], fields: fields)
    }

    private static func candidatesQuery(sortBy: String, genres: [String] = [], fields: String) -> ItemQuery {
        ItemQuery(includeItemTypes: [.movie], sortBy: sortBy, sortOrder: "Descending", limit: 60,
                  enableTotalRecordCount: false, genres: genres.isEmpty ? nil : genres, filters: ["IsUnplayed"],
                  fields: fields)
    }

    private static func reviewRatings(for profile: ProfileKey, session: ServerSession) async -> [JellyfinEnhancedPersonalRating] {
        let cached = session.cachedReviewRatings(for: profile)
        if let cached, cached.isFresh { return Array((cached.ratings ?? []).prefix(reviewLimit)) }
        let recent = await Deadline.race(.seconds(2)) { @MainActor in
            try? await session.loadReviewRatings(for: profile)
        } ?? nil
        return Array((recent?.ratings ?? cached?.ratings ?? []).prefix(reviewLimit))
    }

    // Keep genre weights consistent when Jellyfin metadata mixes languages.
    private static let englishGenres = Dictionary(uniqueKeysWithValues: GenreFilter.primary
        .union(GenreFilter.TaggedGenre.allCases.map(\.englishName))
        .map { (GenreFilter.displayName($0, russian: true), $0) })

    private static func genres(for item: JellyfinItem) -> [String] {
        GenreFilter.displayNames(item.genres ?? [], tags: item.tags, russian: true)
            .compactMap { englishGenres[$0] }.sorted()
    }

    static func applying(_ feedback: [Feedback], to signals: [Signal]) -> [Signal] {
        let previous = Dictionary(signals.map { ($0.item.originKey, $0) }, uniquingKeysWith: { first, _ in first })
        var reacted = Set<String>()
        let updated = feedback.compactMap { feedback -> Signal? in
            let item = feedback.item
            guard reacted.insert(item.originKey).inserted else { return nil }
            let rating = item.userData?.rating.flatMap { (0...10).contains($0) ? $0 : nil }
            var signal = previous[item.originKey] ?? Signal(item: item, watchRank: nil,
                                                            isFavorite: item.userData?.isFavorite == true, rating: rating)
            signal.reaction = feedback.reaction
            return signal
        }
        return updated + signals.filter { !reacted.contains($0.item.originKey) }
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

    static func rankedMovies(_ candidates: [JellyfinItem], weights: [String: Double], watched: [JellyfinItem],
                             suggestedIDs: Set<String> = [], disliked: [JellyfinItem] = []) -> [JellyfinItem] {
        var seen = Set((watched + disliked).flatMap(movieKeys))
        let eligible = candidates.filter { item in
            item.type == .movie && !item.isVirtual && item.userData?.played == false
                && (item.userData?.playbackPositionTicks ?? 0) == 0 && (item.userData?.playedPercentage ?? 0) == 0
        }
        let ranked = eligible.map { item in
            let match = genres(for: item).reduce(0.0) { $0 + weights[$1, default: 0] }
            let favorite: Double = item.userData?.isFavorite == true ? 2 : 0
            let quality = item.communityRating.flatMap { (0...10).contains($0) ? $0 : nil } ?? 0
            let serverRecommendation: Double = suggestedIDs.contains(item.id) ? 1 : 0
            return (item, score: match + favorite + quality / 10 + serverRecommendation)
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

    static func choose(engine: Engine, candidates: [JellyfinItem], signals: [Signal]) async -> ModelReport {
        let provider = engine.provider
        guard candidates.count > 1 else { return .init(provider: provider, outcome: .fallback(.fewCandidates)) }
        switch engine {
        case .automatic:
            let evidence = Array(signals.filter { $0.reaction != nil || !genres(for: $0.item).isEmpty }
                .sorted { abs($0.weight) > abs($1.weight) }.prefix(16))
            guard !evidence.isEmpty else { return .init(provider: provider, outcome: .fallback(.noSignals)) }
            let model = SystemLanguageModel.default
            guard model.availability == .available, model.supportsLocale(Locale(identifier: "en-US")) else {
                return .init(provider: provider, outcome: .fallback(.appleUnavailable))
            }
            return await chooseWithApple(model, candidates: candidates, evidence: evidence)
        case let .local(model, file):
            guard let file else { return .init(provider: provider, outcome: .fallback(.missingWeights)) }
            guard hasMemory(for: model) else { return .init(provider: provider, outcome: .fallback(.lowMemory)) }
            let evidence = Array(signals.filter { $0.weight != 0 }
                .sorted { abs($0.weight) > abs($1.weight) }.prefix(8))
            guard !evidence.isEmpty else { return .init(provider: provider, outcome: .fallback(.noSignals)) }
            let input = AssistantRankingInput(evidence: evidence.map { signal in
                AssistantEvidence(movie: modelMovie(signal.item, favorite: signal.isFavorite),
                                  watched: signal.watchRank != nil, rating: signal.rating, weight: signal.weight,
                                  reaction: signal.reaction)
            }, candidates: candidates.map { modelMovie($0) })
            return await attempt(provider, input: .init(candidates: input.candidates.count, evidence: evidence),
                                 deadline: .seconds(18)) {
                try await AssistantInference.shared.rank(input, model: model, file: file)
            }
        }
    }

    private static func attempt(_ provider: ModelProvider, input: ModelInput, deadline: Duration,
                                operation: @escaping @Sendable () async throws -> Int?) async -> ModelReport {
        let upperBound = input.candidates
        let outcome = await Deadline.race(deadline) { () async -> ModelOutcome in
            do {
                guard let choice = try await operation(), (1...upperBound).contains(choice) else {
                    return .fallback(.noChoice)
                }
                return .selected(choice)
            } catch {
                return .fallback(.engineError)
            }
        } ?? .fallback(.timedOut)
        return ModelReport(provider: provider, outcome: outcome, input: input)
    }

    private static func modelMovie(_ item: JellyfinItem, favorite: Bool? = nil) -> AssistantMovie {
        AssistantMovie(title: item.name, overview: item.overview, genres: genres(for: item),
                       year: item.productionYear, favorite: favorite ?? (item.userData?.isFavorite == true))
    }

    private static func hasMemory(for model: AssistantModel) -> Bool {
        #if targetEnvironment(simulator)
        true
        #else
        // Reserve headroom for the runtime and Mediaflow while it maps the language weights.
        os_proc_available_memory() >= model.asset.bytes + 256 * 1_024 * 1_024
        #endif
    }

    @Generable
    fileprivate struct Choice {
        @Guide(description: "The numeric ID of one movie in the candidate list.")
        let candidateID: Int
    }

    private static func chooseWithApple(_ model: SystemLanguageModel, candidates: [JellyfinItem],
                                        evidence: [Signal]) async -> ModelReport {
        let history = evidence.map { signal in
            let rating = signal.rating.map { String($0) } ?? "unrated"
            let reaction = signal.reaction.map { "; current session reaction=\($0.rawValue)" } ?? ""
            return "\(movieFeatures(signal.item)); watched=\(signal.watchRank != nil); favorite=\(signal.isFavorite); personal rating=\(rating)\(reaction)"
        }.joined(separator: "\n")
        let movies = candidates.enumerated().map { index, item in
            "ID \(index + 1): \(movieFeatures(item)); favorite=\(item.userData?.isFavorite == true)"
        }.joined(separator: "\n")
        let prompt = "Viewer history and preferences (personal ratings are out of 10):\n\(history)\n\nMovie candidates:\n\(movies)"
        let input = ModelInput(candidates: candidates.count, evidence: evidence)
        let currentReactions = input.reactions > 0
            ? "\nGive current session reactions priority over viewing history. Favor matches to current likes and avoid matches to current dislikes."
            : ""
        return await attempt(.apple, input: input, deadline: .seconds(5)) { @MainActor in
            let session = LanguageModelSession(model: model, instructions: """
                Pick one movie for this viewer using their watched genres, favorites and personal ratings.
                Favor similar movies to highly rated and favorite titles and avoid genres the viewer rates poorly.
                Return only a candidate ID from the supplied list in the requested structure.\(currentReactions)
                """)
            return try await session.respond(to: prompt, generating: Choice.self,
                                              options: GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 48))
                .content.candidateID
        }
    }

    private static func movieFeatures(_ item: JellyfinItem) -> String {
        let names = genres(for: item).joined(separator: ", ")
        let year = item.productionYear.map { String($0) } ?? "unknown"
        let length = item.runTimeTicks.map { "\($0 / 600_000_000) min" } ?? "unknown"
        return "\(item.type.rawValue); genres=\(names); year=\(year); runtime=\(length)"
    }
}

extension DependencyContainer {
    func mobileMovieSuggestions(for profile: ProfileKey, jellyfinRecommendations: [JellyfinItem],
                                feedback: [MobileMovieRecommendations.Feedback]) async throws -> MobileMovieRecommendations.Batch {
        let ref = ProfileRef(serverID: profile.serverID, userID: profile.userID)
        guard isActiveProfile(ref) else { throw CancellationError() }
        let client = boundJellyfinClient()
        guard let token = client.accessToken, !token.isEmpty else { throw APIError.unauthorized(message: nil) }
        let recommendations = MobileMovieRecommendations(profile: profile, library: JellyfinLibraryService(client: client))
        let models = AssistantModelStore.shared
        let revision = models.revision
        let engine: MobileMovieRecommendations.Engine = models.selected.map {
            .local($0, models.installedURL(for: $0))
        } ?? .automatic
        let results = try await recommendations.load(session: sessionRegistry.active, engine: engine,
                                                      jellyfinRecommendations: jellyfinRecommendations, feedback: feedback)
        guard isActiveProfile(ref), jellyfinClient.accessToken == token, models.revision == revision else {
            throw CancellationError()
        }
        return results
    }
}
#endif
