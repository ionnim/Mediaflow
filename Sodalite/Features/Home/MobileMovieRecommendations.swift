#if os(iOS) || os(tvOS)
import CryptoKit
import Foundation
#if os(iOS)
import FoundationModels
#endif
import MediaflowAI
import Observation
import os
import UIKit

struct MobileMovieRecommendations {
    let profile: ProfileKey
    let library: JellyfinLibraryServiceProtocol
    private let index: MobileMovieLibraryIndex

    init(profile: ProfileKey, library: JellyfinLibraryServiceProtocol, index: MobileMovieLibraryIndex = .shared) {
        self.profile = profile
        self.library = library
        self.index = index
    }

    private static let catalogueFields = "ProviderIds,Genres,Tags,Overview,People"
    private static let movieFields = JellyfinEndpoint.homeRowFields + ",Genres,Tags,Overview,People"
    private static let historyLimit = 25
    private static let cataloguePageSize = 200
    private static let candidateLimit = 300
    private static let popularCandidateLimit = 100

    struct Signal: Sendable {
        let item: JellyfinItem
        let watchRank: Int?
        let isFavorite: Bool
        let rating: Double?
        var reaction: AssistantReaction? = nil
        var savedMatch = false

        var matchWeight: Double { savedMatch && reaction == nil && (rating ?? 6) >= 6 ? 4 : 0 }

        var weight: Double {
            if let reaction { return reaction == .like ? 12 : -12 }
            let watchWeight: Double = watchRank.map { $0 < 10 ? 2 : 1 } ?? 0
            return watchWeight + (isFavorite ? 3 : 0) + (rating.map { ($0 - 6) * 1.5 } ?? 0) + matchWeight
        }
    }

    struct Feedback: Sendable {
        let item: JellyfinItem
        let reaction: AssistantReaction
    }

    enum Engine {
        case automatic
        case local(AssistantModel, URL?)

        var provider: ModelProvider {
            switch self {
            case .automatic:
                #if os(iOS)
                .apple
                #else
                .metadata
                #endif
            case .local(let model, _): .local(model)
            }
        }
    }

    nonisolated enum ModelProvider: Equatable, Sendable {
        case apple, metadata, local(AssistantModel)

        var name: String {
            switch self {
            case .apple: "Apple Intelligence"
            case .metadata: String(localized: "settings.assistant.index.jellyfin")
            case .local(let model): "\(model.asset.name) · \(model.asset.format)"
            }
        }

        var logName: String {
            switch self {
            case .apple: "Foundation Models"
            case .metadata: "metadata"
            case .local(let model): "local \(model.rawValue)"
            }
        }
    }

    nonisolated struct SavedMatch: Codable, Equatable, Sendable {
        let itemID: String
        // Keep previously saved picks readable if a model is removed from the catalogue.
        let source: String
    }

    nonisolated enum Fallback: String, Sendable {
        case fewCandidates, noSignals, appleUnavailable, metadataOnly, missingWeights, lowMemory, noChoice, engineError, timedOut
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

        init(candidates: Int, evidence: [Signal], extraRatings: Int = 0) {
            self.candidates = candidates
            history = evidence.count
            watched = evidence.count { $0.watchRank != nil }
            favorites = evidence.count { $0.isFavorite }
            rated = evidence.count { $0.rating != nil } + extraRatings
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
        let usedHarrier: Bool
        let importedMoodCount: Int

        init(candidates: [JellyfinItem], jellyfinIDs: Set<String>, model: ModelReport, elapsed: Duration,
             usedHarrier: Bool = false, verified: [JellyfinItem]? = nil, importedMoodCount: Int = 0) {
            items = Array(MobileMovieRecommendations.prioritize(model.selection, in: candidates)
                .compactMap { item in
                    if let verified { return verified.first { $0.id == item.id } }
                    return item
                }.prefix(1))
            candidateCount = candidates.count
            jellyfinCandidateCount = candidates.count { jellyfinIDs.contains($0.id) }
            self.model = model
            self.elapsed = elapsed
            self.usedHarrier = usedHarrier
            self.importedMoodCount = importedMoodCount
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

    struct PreparedProfile: Sendable {
        let watched: [JellyfinItem]
        let history: [Signal]
        let favoriteActors: [String]
        let extraRatings: [String]
        let reviewNotes: [String]
        let modelProfile: AssistantRankingInput.Profile

        var rankingInput: AssistantRankingInput {
            AssistantRankingInput(evidence: [], candidates: [], extraRatings: extraRatings,
                                  reviewNotes: reviewNotes, profile: modelProfile)
        }
    }

    func prepareProfile(session: ServerSession, vectors: Bool = false) async throws -> PreparedProfile {
        async let snapshot = catalogue(vectors: vectors)
        async let preferences = loadPreferences(session: session)
        let (catalogue, _, _) = try await snapshot
        let (watched, favorites, people, ratings) = await preferences
        try Task.checkCancellation()

        let history = Self.history(catalogue: catalogue.movies, watched: watched, favorites: favorites, ratings: ratings)
        let matchedKeys = Set(history.compactMap { JellyfinEnhancedReviewKey($0.item) })
        let matchedIDs = Set(history.map { $0.item.id })
        let extraRatings = ratings.filter { !matchedKeys.contains($0.key) && !matchedIDs.contains($0.id) }
            .map { "\($0.name) | \(String(format: "%.1f", $0.score))/10" }
        let reviewNotes = (session.cachedActivityReviews(for: profile) ?? [])
            .filter { $0.title.type == "Movie" && $0.isBy(profile.userID) }
            .sorted { $0.date > $1.date }
            .compactMap { review -> String? in
                guard let text = review.content, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return "\(review.title.name) | \(text)"
            }
        let actors = Self.actorPreferences(history, favorites: people)
        let counts = ModelInput(candidates: 0, evidence: history, extraRatings: extraRatings.count)
        let modelProfile = AssistantRankingInput.Profile(scope: profile.storageScope, evidence: history.map { Self.modelEvidence($0) },
                                                         actors: actors.names, summary: Self.profileSummary(for: history, counts: counts))
        return PreparedProfile(watched: watched, history: history, favoriteActors: people, extraRatings: extraRatings,
                               reviewNotes: reviewNotes, modelProfile: modelProfile)
    }

    func load(preparedProfile: Task<PreparedProfile, Error>, engine: Engine = .automatic, indexFile: URL? = nil,
              jellyfinRecommendations: [JellyfinItem] = [], feedback: [Feedback] = [],
              alreadyShown: [JellyfinItem] = [], execution: AssistantExecution = .accelerated,
              metrics: AssistantRunMetrics? = nil, viewingRequest: AssistantViewingRequest = .init(),
              onBuildingIndex: @MainActor (Bool) -> Void = { _ in }) async throws -> Batch {
        let start = ContinuousClock.now
        let canIndex = indexFile != nil && Self.hasMemory(for: .harrier)
        var showingFirstBuild = false
        defer { if showingFirstBuild { onBuildingIndex(false) } }

        let catalogueStart = metrics?.begin(.catalogue)
        let (snapshot, fromCache, remote) = try await catalogue(vectors: canIndex)
        let catalogue = snapshot.movies
        if let catalogueStart { metrics?.end(.catalogue, since: catalogueStart) }
        metrics?.catalogue(movies: catalogue.count, fromCache: fromCache)
        let moods: MovieMoods
        if let remote { moods = remote.moods }
        else { moods = await index.importedMoods(for: profile) }
        let importedMoodCount = catalogue.lazy.filter { moods[$0.id] != nil }.count
        let preferencesStart = metrics?.begin(.preferences)
        let preferences = try await preparedProfile.value
        if let preferencesStart { metrics?.end(.preferences, since: preferencesStart) }
        try Task.checkCancellation()

        let currentFeedback = feedback.filter { $0.item.serverID == profile.serverID }
        let savedMatches = await index.savedMatches(for: profile)
        let matchIDs = Set(savedMatches.map(\.itemID))
        let matchedMovies = Dictionary(catalogue.lazy.filter { matchIDs.contains($0.id) }.map { ($0.id, $0) },
                                       uniquingKeysWith: { first, _ in first })
        let signals = Self.applying(currentFeedback, to: preferences.history,
                                    savedMatches: savedMatches.compactMap { matchedMovies[$0.itemID] })
        let seen = alreadyShown.filter { $0.serverID == profile.serverID }
        let recommendedIDs = Set(jellyfinRecommendations.lazy.filter { $0.serverID == profile.serverID }.map(\.id))
        var vectors: [String: [Float]] = [:]
        if let indexFile, canIndex, remote?.includesVectors != false {
            do {
                let serverVectors = remote?.vectors ?? [:]
                if remote != nil, serverVectors.count == catalogue.count {
                    vectors = serverVectors
                    metrics?.index(vectors: vectors.count)
                } else if let cached = await index.preparedVectors(for: profile, catalogue: snapshot.id) {
                    let cachedAt = metrics?.begin(.indexCache)
                    vectors = cached
                    metrics?.index(vectors: vectors.count)
                    if let cachedAt { metrics?.end(.indexCache, since: cachedAt) }
                } else {
                    showingFirstBuild = !(await index.hasCompleteIndex(for: profile))
                    if showingFirstBuild { onBuildingIndex(true) }
                    let documents = catalogue.lazy.filter { !$0.isVirtual }.map { ($0.id, Self.modelMovie($0)) }
                    vectors = try await index.vectors(for: profile, movies: Array(documents), file: indexFile,
                                                      catalogue: snapshot.id, execution: execution, metrics: metrics,
                                                      supplied: serverVectors)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                LogTap.shared.note("[HomeAssistant] Harrier index unavailable, using Jellyfin metadata")
            }
        }
        if showingFirstBuild {
            showingFirstBuild = false
            onBuildingIndex(false)
        }
        let shortlistStart = metrics?.begin(.shortlist)
        let actorPreferences = Self.actorPreferences(signals, favorites: preferences.favoriteActors)
        let query = viewingRequest.searchTerms.retrievalText
        var queryVector: [Float] = []
        if let indexFile, !vectors.isEmpty, !query.isEmpty {
            do {
                queryVector = try await AssistantInference.shared.libraryQueryVector(query, file: indexFile, execution: execution)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                LogTap.shared.note("[HomeAssistant] Harrier query unavailable, using Jellyfin metadata")
            }
        }
        let plan = Self.candidatePool(catalogue, signals: signals, watched: preferences.watched + seen,
                                      feedback: currentFeedback, suggestedIDs: recommendedIDs,
                                      actorPreferences: actorPreferences, vectors: vectors, moods: moods,
                                      viewingRequest: viewingRequest, queryVector: queryVector)
        if let shortlistStart { metrics?.end(.shortlist, since: shortlistStart) }
        let rankingStart = metrics?.begin(.ranking)
        var report = await Self.choose(engine: engine, candidates: plan.movies, signals: signals, genres: plan.genres,
                                       actors: actorPreferences, extraRatings: preferences.extraRatings, cachedProfile: preferences.modelProfile,
                                       reviewNotes: preferences.reviewNotes, direction: plan.direction, execution: execution, metrics: metrics,
                                       moods: moods, viewingRequest: viewingRequest, requestedCredits: plan.requestedCredits)
        if let rankingStart { metrics?.end(.ranking, since: rankingStart) }
        try Task.checkCancellation()

        // A shared server can mark a cached candidate watched or revoke access during inference.
        let verifyStart = metrics?.begin(.verify)
        let toVerify = Array(Self.prioritize(report.selection, in: plan.movies).prefix(8))
        let verified = try await verify(toVerify)
        if let verifyStart { metrics?.end(.verify, since: verifyStart) }
        if let selection = report.selection, !verified.contains(where: { $0.id == plan.movies[selection - 1].id }) {
            report = .init(provider: report.provider, outcome: .fallback(.noChoice), input: report.input)
        }
        let batch = Batch(candidates: plan.movies, jellyfinIDs: recommendedIDs, model: report,
                          elapsed: start.duration(to: .now), usedHarrier: !vectors.isEmpty, verified: verified,
                          importedMoodCount: importedMoodCount)
        let source = report.selection == nil ? "metadata" : report.provider.logName
        let fallback = if case .fallback(let reason) = report.outcome { ", reason=\(reason.rawValue)" } else { "" }
        LogTap.shared.note("[HomeAssistant] \(source), candidates=\(batch.candidateCount), modelInput=\(report.input?.candidates ?? 0), cards=\(batch.items.count), moodLabels=\(batch.importedMoodCount), elapsedMs=\(batch.elapsedMilliseconds)\(fallback)")
        return batch
    }

    private func catalogue(vectors: Bool) async throws -> (MobileMovieLibraryIndex.Catalogue, Bool, MobileAssistantServerIndex?) {
        if let remote = try await pluginCatalogue(vectors: vectors) {
            return (remote.catalogue, remote.fromCache, remote.index)
        }
        let local = try await index.movies(for: profile) {
            try await allItems(of: .movie, fields: Self.catalogueFields)
        }
        return (local.0, local.1, nil)
    }

    fileprivate func pluginCatalogue(vectors: Bool) async throws -> MobileMovieLibraryIndex.ServerCatalogue? {
        guard let service = library as? JellyfinLibraryService else { return nil }
        let scope = try service.assistantIndexScope(for: profile)
        return try await index.serverIndex(for: scope, vectors: vectors) { vectors, previous in
            try await service.assistantIndex(for: scope, vectors: vectors, previous: previous)
        }
    }

    private func loadPreferences(session: ServerSession) async
        -> ([JellyfinItem], [JellyfinItem]?, [String], [JellyfinEnhancedPersonalRating]) {
        async let recent = try? items(for: ItemQuery(
            includeItemTypes: [.movie], sortBy: "DatePlayed", sortOrder: "Descending", limit: Self.historyLimit,
            enableTotalRecordCount: false, filters: ["IsPlayed"], fields: Self.movieFields
        ))
        async let favorites = try? allItems(of: .movie, favorite: true, fields: Self.movieFields)
        async let people = try? library.getFavoritePeople(userID: profile.userID)
        async let ratings = Self.reviewRatings(for: profile, session: session)
        return await ((recent ?? []).filter { $0.userData?.played == true }, favorites,
                      (people ?? []).map(\.name), ratings.filter { $0.key.mediaType == "movie" })
    }

    private static func history(catalogue: [JellyfinItem], watched: [JellyfinItem], favorites: [JellyfinItem]?,
                                ratings: [JellyfinEnhancedPersonalRating]) -> [Signal] {
        let favorites = favorites ?? catalogue.filter { $0.userData?.isFavorite == true }
        let watchedRanks = Dictionary(watched.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: min)
        let favoriteIDs = Set(favorites.map(\.id))
        let scores = Dictionary(ratings.map { ($0.key, $0.score) }, uniquingKeysWith: { first, _ in first })
        let scoresByID = Dictionary(ratings.map { ($0.id, $0.score) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        return (watched + favorites + catalogue).compactMap { item in
            let score = JellyfinEnhancedReviewKey(item).flatMap { scores[$0] } ?? scoresByID[item.id] ?? item.userData?.rating
            let rating = score.flatMap { (0...10).contains($0) ? $0 : nil }
            let rank = watchedRanks[item.id]
            let favorite = favoriteIDs.contains(item.id)
            guard rank != nil || favorite || rating != nil else { return nil }
            let keys = movieKeys(item)
            guard seen.isDisjoint(with: keys) else { return nil }
            seen.formUnion(keys)
            return Signal(item: item, watchRank: rank, isFavorite: favorite, rating: rating)
        }
    }

    private func verify(_ candidates: [JellyfinItem]) async throws -> [JellyfinItem] {
        guard !candidates.isEmpty else { return [] }
        return try await items(for: ItemQuery(ids: candidates.map(\.id), includeItemTypes: [.movie],
                                              enableTotalRecordCount: false, fields: Self.movieFields,
                                              bypassesResponseCache: true))
            .filter(Self.isEligible)
    }

    private func items(for query: ItemQuery) async throws -> [JellyfinItem] {
        try Task.checkCancellation()
        let response = try await library.getItems(userID: profile.userID, query: query)
        return response.items.compactMap { item in
            guard item.serverID == nil || item.serverID == profile.serverID else { return nil }
            return item.stamped(serverID: profile.serverID)
        }
    }

    private func allItems(of type: ItemType, favorite: Bool? = nil, fields: String) async throws -> [JellyfinItem] {
        var values: [JellyfinItem] = []
        var seen = Set<String>()
        var offset = 0
        while true {
            let page = try await items(for: ItemQuery(includeItemTypes: [type], sortBy: "SortName",
                                                      sortOrder: "Ascending", limit: Self.cataloguePageSize,
                                                      startIndex: offset, enableTotalRecordCount: false,
                                                      isFavorite: favorite, fields: fields))
            let unique = page.filter { seen.insert($0.id).inserted }
            values.append(contentsOf: unique)
            if unique.isEmpty || page.count < Self.cataloguePageSize { return values }
            offset += page.count
        }
    }

    private static func reviewRatings(for profile: ProfileKey, session: ServerSession) async -> [JellyfinEnhancedPersonalRating] {
        let cached = session.cachedReviewRatings(for: profile)
        if let cached, cached.isFresh, let ratings = cached.ratings { return ratings }
        return (try? await session.loadReviewRatings(for: profile, canRequestActivity: false).ratings) ?? cached?.ratings ?? []
    }

    // Keep genre weights consistent when Jellyfin metadata mixes languages.
    private static let englishGenres = Dictionary(uniqueKeysWithValues: GenreFilter.primary
        .union(GenreFilter.TaggedGenre.allCases.map(\.englishName))
        .map { (GenreFilter.displayName($0, russian: true), $0) })

    private static func genres(for item: JellyfinItem) -> [String] {
        GenreFilter.displayNames(item.genres ?? [], tags: item.tags, russian: true)
            .map { englishGenres[$0] ?? $0 }
    }

    private static func genreShare(at position: Int) -> Double {
        switch position {
        case 0: 1
        case 1: 0.35
        default: 0.15
        }
    }

    struct ActorPreferences {
        let names: [String]
        let weights: [String: Double]
    }

    static func actorPreferences(_ signals: [Signal], favorites: [String]) -> ActorPreferences {
        var names: [String: String] = [:]
        var weights: [String: Double] = [:]
        for signal in signals where signal.weight != 0 {
            let cast = actors(for: signal.item)
            let weight = signal.weight / Double(max(1, cast.count))
            for name in cast {
                let key = name.lowercased()
                names[key] = name
                weights[key, default: 0] += weight
            }
        }
        let explicitBoost = max(4, weights.values.max() ?? 0)
        for name in favorites {
            let key = name.lowercased()
            names[key] = name
            weights[key, default: 0] += explicitBoost
        }
        let order = weights.filter { $0.value > 0 }.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }
        return ActorPreferences(names: order.compactMap { names[$0.key] }, weights: weights)
    }

    private static func actors(for item: JellyfinItem) -> [String] {
        (item.people ?? []).lazy.filter(isActor)
            .prefix(8).map(\.name)
    }

    private static func isActor(_ person: PersonInfo) -> Bool { person.type?.lowercased() == "actor" }

    static func applying(_ feedback: [Feedback], to signals: [Signal], savedMatches: [JellyfinItem] = []) -> [Signal] {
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
        let combined = updated + signals.filter { !reacted.contains($0.item.originKey) }
        guard !savedMatches.isEmpty else { return combined }
        var remaining = Set(savedMatches.map(\.originKey))
        let withMatches = combined.map { signal in
            var signal = signal
            if remaining.remove(signal.item.originKey) != nil { signal.savedMatch = true }
            return signal
        }
        let newMatches = savedMatches.compactMap { item -> Signal? in
            guard remaining.remove(item.originKey) != nil else { return nil }
            let rating = item.userData?.rating.flatMap { (0...10).contains($0) ? $0 : nil }
            return Signal(item: item, watchRank: nil, isFavorite: item.userData?.isFavorite == true,
                          rating: rating, savedMatch: true)
        }
        return withMatches + newMatches
    }

    static func genreWeights(for signals: [Signal]) -> [String: Double] {
        var weights: [String: Double] = [:]
        for signal in signals {
            let names = genres(for: signal.item)
            let total = names.indices.reduce(0.0) { $0 + genreShare(at: $1) }
            for (position, name) in names.enumerated() {
                weights[name, default: 0] += signal.weight * genreShare(at: position) / total
            }
        }
        return weights
    }

    static func rankedMovies(_ candidates: [JellyfinItem], weights: [String: Double], watched: [JellyfinItem],
                             suggestedIDs: Set<String> = [], disliked: [JellyfinItem] = [],
                             requestPriority: (JellyfinItem) -> (Int, Double) = { _ in (0, 0) },
                             additionalScore: (JellyfinItem) -> Double = { _ in 0 }) -> [JellyfinItem] {
        var seen = Set((watched + disliked).flatMap(movieKeys))
        let eligible = candidates.filter(isEligible)
        let scored: [(item: JellyfinItem, priority: (Int, Double), score: Double)] = eligible.map { item in
            let match: Double = genres(for: item).enumerated().reduce(0.0) {
                $0 + weights[$1.element, default: 0] * genreShare(at: $1.offset)
            }
            let favorite: Double = item.userData?.isFavorite == true ? 2 : 0
            let rating: Double = item.communityRating ?? 0
            let quality: Double = (0.0...10.0).contains(rating) ? rating / 10 : 0
            let serverRecommendation: Double = suggestedIDs.contains(item.id) ? 1 : 0
            let score = match + favorite + quality + serverRecommendation + additionalScore(item)
            return (item, requestPriority(item), score)
        }
        let ranked = scored.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            return lhs.score == rhs.score ? lhs.item.id < rhs.item.id : lhs.score > rhs.score
        }
        return ranked.compactMap { item, _, _ -> JellyfinItem? in
            let keys = movieKeys(item)
            guard seen.isDisjoint(with: keys) else { return nil }
            seen.formUnion(keys)
            return item
        }
    }

    private static func isEligible(_ item: JellyfinItem) -> Bool {
        item.type == .movie && !item.isVirtual && item.userData?.played == false
            && (item.userData?.playbackPositionTicks ?? 0) == 0 && (item.userData?.playedPercentage ?? 0) == 0
    }

    struct CandidatePool {
        let movies: [JellyfinItem]
        let genres: [String]
        let direction: AssistantRankingInput.Direction
        var requestedCredits: [String: AssistantMovie.RequestedCredits] = [:]
    }

    private struct RequestMatch {
        let credits: AssistantMovie.RequestedCredits
        let lexical: Double
        let relevance: Double
        let excluded: Bool

        var creditCount: Int { credits.actors.count + credits.characters.count }
    }

    typealias MovieMoods = [String: [AssistantMovieMood]]

    static func candidatePool(_ catalogue: [JellyfinItem], signals: [Signal], watched: [JellyfinItem],
                              feedback: [Feedback], suggestedIDs: Set<String> = [],
                              actorPreferences: ActorPreferences = .init(names: [], weights: [:]),
                              vectors: [String: [Float]] = [:], moods: MovieMoods = [:],
                              viewingRequest: AssistantViewingRequest = .init(), queryVector: [Float] = []) -> CandidatePool {
        let weights = genreWeights(for: signals)
        let genreOrder = weights.filter { $0.value > 0 }.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.map(\.key)
        let recentDislikes = feedback.prefix { $0.reaction == .dislike }.map(\.item)
        let shift = recentDislikes.count >= 2
        let liked = shift ? nil : feedback.first { $0.reaction == .like }?.item
        let direction: AssistantRankingInput.Direction = if shift { .change }
            else if !recentDislikes.isEmpty { .adjust }
            else if liked != nil { .similar }
            else { .usual }

        let scale = max(1, weights.values.map(abs).max() ?? 0)
        let actorScale = max(1, actorPreferences.weights.values.map(abs).max() ?? 0)
        let preference = preferenceVector(signals, vectors: vectors)
        var moodWeights: [AssistantMovieMood: Double] = [:]
        for signal in signals where signal.reaction == nil && (signal.isFavorite || signal.rating != nil || signal.savedMatch) {
            for (position, mood) in (moods[signal.item.id] ?? []).enumerated() {
                moodWeights[mood, default: 0] += signal.weight * genreShare(at: position)
            }
        }
        let moodScale = max(1, moodWeights.values.map(abs).max() ?? 0)
        let likedMoods = liked.flatMap { moods[$0.id] } ?? []
        let dislikedMoods = recentDislikes.prefix(4).compactMap { moods[$0.id] }
        let requested = viewingRequest.searchTerms
        let moodEligible = requested.unwantedMoods.isEmpty ? catalogue : catalogue.filter { movie in
            requested.unwantedMoods.isDisjoint(with: moods[movie.id] ?? [])
        }
        let textMatches = viewingRequest.text.isEmpty ? [:] : requestMatches(in: moodEligible, request: requested,
                                                                           vectors: vectors, queryVector: queryVector)
        let eligible = textMatches.isEmpty ? moodEligible : moodEligible.filter { textMatches[$0.id]?.excluded != true }
        let ranked = rankedMovies(eligible, weights: weights, watched: watched, suggestedIDs: suggestedIDs,
                                  disliked: feedback.filter { $0.reaction == .dislike }.map(\.item), requestPriority: { movie in
            guard let match = textMatches[movie.id] else { return (0, 0) }
            return (match.creditCount, match.relevance)
        }) { movie in
            let semantic = vectors[movie.id].map { dot($0, preference) } ?? 0
            let cast = actors(for: movie).map { actorPreferences.weights[$0.lowercased(), default: 0] }.max() ?? 0
            let affinity = liked.map { similarity(movie, $0, vectors: vectors) } ?? 0
            let avoidance = recentDislikes.prefix(4).map { similarity(movie, $0, vectors: vectors) }.max() ?? 0
            let actorBoost = 0.17 * cast / actorScale
            let recentBoost = 0.8 * affinity - (shift ? 1.1 : 0.5) * avoidance
            let tags = moods[movie.id] ?? []
            let taste = tags.enumerated().reduce(0.0) {
                $0 + moodWeights[$1.element, default: 0] * genreShare(at: $1.offset)
            } / moodScale
            let similar = moodOverlap(tags, likedMoods)
            let change = dislikedMoods.map { moodOverlap(tags, $0) }.max() ?? 0
            let moodBoost = 0.18 * taste + 0.65 * similar - (shift ? 0.65 : 0.42) * change
            let requestBoost = viewingRequest.isEmpty ? 0 : requestedMoodScore(movie, moods: tags, request: requested)
            return scale * (0.35 * semantic + actorBoost + recentBoost + moodBoost + requestBoost)
        }

        if !viewingRequest.isEmpty {
            if let best = ranked.first.flatMap({ textMatches[$0.id] }),
               best.creditCount > 0 || (requested.hasTextTerms && best.relevance > 0) {
                // Credits and concrete plot matches set the scope before history or mood can narrow it.
                var matching = ranked[...]
                if best.creditCount > 0 {
                    matching = matching.prefix(while: { textMatches[$0.id]?.creditCount == best.creditCount })
                }
                if best.lexical >= (best.creditCount > 0 ? 0.60 : 0.75) {
                    let threshold = best.relevance - 0.40
                    matching = matching.prefix(while: { (textMatches[$0.id]?.relevance ?? -.infinity) >= threshold })
                }
                let movies = Array(matching.prefix(candidateLimit))
                let credits = best.creditCount == 0 ? [:] : Dictionary(uniqueKeysWithValues: movies.compactMap { movie in
                    textMatches[movie.id].map { (movie.id, $0.credits) }
                })
                return CandidatePool(movies: movies, genres: [], direction: direction, requestedCredits: credits)
            }
            let chosen = Set(viewingRequest.moods).subtracting(requested.unwantedMoods)
            let exact = chosen.isEmpty ? [] : ranked.filter { movie in
                chosen.isSubset(of: moods[movie.id] ?? [])
            }
            return CandidatePool(movies: Array((exact.isEmpty ? ranked : exact).prefix(candidateLimit)),
                                 genres: [], direction: direction)
        }

        let rejectedGenres = Set(recentDislikes.compactMap { genres(for: $0).first })
        let alternatives = shift ? ranked.filter { movie in
            genres(for: movie).first.map { !rejectedGenres.contains($0) } ?? true
        } : []
        let available = alternatives.isEmpty ? ranked : alternatives
        let preferred = liked.flatMap { genres(for: $0).first }.map { mainGenre in
            [mainGenre] + genreOrder.filter { $0 != mainGenre }
        } ?? genreOrder
        let leading = Array(preferred.filter { !shift || !rejectedGenres.contains($0) }.prefix(3))
        let matching = leading.isEmpty ? available : available.filter { !Set(genres(for: $0)).isDisjoint(with: leading) }
        var pool = matching.isEmpty ? available : matching
        if pool.count > candidateLimit {
            pool = Array(pool.enumerated().sorted {
                let lhs = $0.element.communityRating ?? -1
                let rhs = $1.element.communityRating ?? -1
                return lhs == rhs ? $0.offset < $1.offset : lhs > rhs
            }.prefix(popularCandidateLimit).map(\.element))
            let topIDs = Set(pool.map(\.id))
            pool = available.filter { topIDs.contains($0.id) }
        }
        if shift, alternatives.isEmpty, pool.count > 1 {
            let leastSimilar = pool.map { movie in
                (movie, recentDislikes.prefix(4).map { similarity(movie, $0, vectors: vectors) }.max() ?? 0)
            }.sorted { $0.1 < $1.1 }
            let diverseIDs = Set(leastSimilar.prefix(max(1, (pool.count + 2) / 3)).map { $0.0.id })
            pool = pool.filter { diverseIDs.contains($0.id) }
        }
        return CandidatePool(movies: pool, genres: leading, direction: direction)
    }

    private static func moodOverlap(_ left: [AssistantMovieMood], _ right: [AssistantMovieMood]) -> Double {
        guard let primary = left.first, let reference = right.first else { return 0 }
        if primary == reference { return 1 }
        return left.contains(where: right.contains) ? 0.6 : 0
    }

    private static func requestMatches(in movies: [JellyfinItem], request: AssistantViewingRequest.SearchTerms,
                                       vectors: [String: [Float]], queryVector: [Float]) -> [String: RequestMatch] {
        var mentions: [String: AssistantViewingRequest.SearchTerms.CreditMention] = [:]
        func mention(_ value: String, character: Bool) -> AssistantViewingRequest.SearchTerms.CreditMention {
            let key = (character ? "role:" : "actor:") + value
            if let result = mentions[key] { return result }
            let result = request.creditMention(value, character: character)
            mentions[key] = result
            return result
        }

        var matches: [String: RequestMatch] = [:]
        for movie in movies where isEligible(movie) {
            var actors: [String] = []
            var characters: [String] = []
            var excluded = false
            for person in movie.people ?? [] where isActor(person) {
                switch mention(person.name, character: false) {
                case .wanted: if !actors.contains(person.name) { actors.append(person.name) }
                case .unwanted: excluded = true
                case .none: break
                }
                for role in person.role?.components(separatedBy: CharacterSet(charactersIn: "/;")) ?? [] {
                    let name = role.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { continue }
                    switch mention(name, character: true) {
                    case .wanted: if !characters.contains(name) { characters.append(name) }
                    case .unwanted: excluded = true
                    case .none: break
                    }
                }
            }
            let genres = genres(for: movie)
            let genresInRussian = genres.map { GenreFilter.displayName($0, russian: true) }
            let head = ([movie.name, movie.originalTitle ?? ""] + genres + genresInRussian).joined(separator: " ")
            let lexical = request.textScore(titleAndGenres: head, plot: String((movie.overview ?? "").prefix(1_500)))
            let semantic = queryVector.isEmpty ? 0 : vectors[movie.id].map { dot($0, queryVector) } ?? 0
            matches[movie.id] = RequestMatch(credits: .init(actors: actors, characters: characters), lexical: lexical,
                                            relevance: lexical + semantic, excluded: excluded)
        }
        return matches
    }

    private static func requestedMoodScore(_ movie: JellyfinItem, moods: [AssistantMovieMood],
                                           request: AssistantViewingRequest.SearchTerms) -> Double {
        let genres = genres(for: movie)
        let known = moods.filter(\.isDetailed)
        let quality = known.isEmpty ? 0.42 : 1.0
        let relevant = known.isEmpty ? approximateMoods(for: genres, tone: moods.first) : known
        let matches = Double(relevant.enumerated().filter { request.wantedMoods.contains($0.element) }.count)
        let leading = relevant.first.map { request.wantedMoods.contains($0) } ?? false
        let excludes = request.unwantedMoods.isDisjoint(with: relevant) ? 0.0 : 1.4
        return quality * (matches + (leading ? 0.8 : 0) - excludes)
    }

    private static func approximateMoods(for genres: [String], tone: AssistantMovieMood?) -> [AssistantMovieMood] {
        let mappings: [String: AssistantMovieMood] = [
            "Comedy": .funny, "Family": .cozy, "Romance": .romantic, "Action": .exciting,
            "Adventure": .exciting, "Thriller": .tense, "Horror": .dark
        ]
        if tone == .heavy { return [.dark, .sad] }
        return Array(genres.prefix(2).compactMap { mappings[$0] })
    }

    private static func preferenceVector(_ signals: [Signal], vectors: [String: [Float]]) -> [Float] {
        guard let size = vectors.values.first?.count else { return [] }
        var result = [Float](repeating: 0, count: size)
        for signal in signals {
            guard let vector = vectors[signal.item.id], vector.count == size else { continue }
            for i in vector.indices { result[i] += vector[i] * Float(signal.weight) }
        }
        let length = sqrt(result.reduce(Float.zero) { $0 + $1 * $1 })
        return length > 0 ? result.map { $0 / length } : []
    }

    private static func dot(_ lhs: [Float], _ rhs: [Float]) -> Double {
        guard lhs.count == rhs.count else { return 0 }
        return Double(zip(lhs, rhs).reduce(Float.zero) { $0 + $1.0 * $1.1 })
    }

    private static func similarity(_ lhs: JellyfinItem, _ rhs: JellyfinItem, vectors: [String: [Float]]) -> Double {
        let lhsGenres = genres(for: lhs)
        let rhsGenres = genres(for: rhs)
        let primary = lhsGenres.first != nil && lhsGenres.first == rhsGenres.first ? 0.32 : 0
        let sharedGenres = overlap(Set(lhsGenres), Set(rhsGenres))
        let plot: (JellyfinItem) -> Set<String> = { item in
            Set((item.overview ?? "").prefix(500).lowercased().split { !$0.isLetter }
                .filter { $0.count > 4 }.map(String.init))
        }
        let metadata = primary + 0.18 * sharedGenres + 0.4 * overlap(plot(lhs), plot(rhs))
        guard let a = vectors[lhs.id], let b = vectors[rhs.id] else { return metadata }
        return 0.55 * max(0, dot(a, b)) + 0.45 * metadata
    }

    private static func overlap(_ lhs: Set<String>, _ rhs: Set<String>) -> Double {
        Double(lhs.intersection(rhs).count) / Double(max(1, lhs.union(rhs).count))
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

    static func choose(engine: Engine, candidates: [JellyfinItem], signals: [Signal], genres: [String] = [],
                       actors: ActorPreferences = .init(names: [], weights: [:]), extraRatings: [String] = [],
                       cachedProfile: AssistantRankingInput.Profile? = nil,
                       reviewNotes: [String] = [],
                       direction: AssistantRankingInput.Direction = .usual, execution: AssistantExecution = .accelerated,
                       metrics: AssistantRunMetrics? = nil, moods: MovieMoods = [:],
                       viewingRequest: AssistantViewingRequest = .init(),
                       requestedCredits: [String: AssistantMovie.RequestedCredits] = [:]) async -> ModelReport {
        let provider = engine.provider
        if provider == .metadata { return .init(provider: provider, outcome: .fallback(.metadataOnly)) }
        guard candidates.count > 1 else { return .init(provider: provider, outcome: .fallback(.fewCandidates)) }
        let evidence = signals.filter { $0.weight != 0 || $0.watchRank != nil || $0.rating != nil || $0.isFavorite }
        let hasSignals = !evidence.isEmpty || !actors.names.isEmpty || !extraRatings.isEmpty || !reviewNotes.isEmpty || !viewingRequest.isEmpty
        let finalists = candidates.prefix(AssistantRecommendationLimits.candidates)
        let counts = ModelInput(candidates: finalists.count, evidence: evidence, extraRatings: extraRatings.count)
        let input = AssistantRankingInput(evidence: evidence.map { modelEvidence($0, moods: moods[$0.item.id] ?? []) },
                                          candidates: finalists.map { modelMovie($0, moods: moods[$0.id] ?? [],
                                                                                 requestedCredits: requestedCredits[$0.id] ?? .init()) },
                                          preferredGenres: genres, preferredActors: actors.names, extraRatings: extraRatings,
                                          reviewNotes: reviewNotes, profileSummary: profileSummary(for: evidence, counts: counts),
                                          direction: direction, profile: cachedProfile, viewingRequest: viewingRequest)
        let metrics = metrics ?? AssistantRunMetrics(measuresResources: false)
        var report: ModelReport
        switch engine {
        case .automatic:
            guard hasSignals else { return .init(provider: provider, outcome: .fallback(.noSignals)) }
            #if os(iOS)
            let model = SystemLanguageModel.default
            guard model.availability == .available, model.supportsLocale(Locale(identifier: "en-US")) else {
                return .init(provider: provider, outcome: .fallback(.appleUnavailable))
            }
            metrics.ranking(backend: "Apple Intelligence · Foundation Models", context: model.contextSize)
            report = await chooseWithApple(model, ranking: input, counts: counts, metrics: metrics)
            #else
            return .init(provider: provider, outcome: .fallback(.metadataOnly))
            #endif
        case let .local(model, file):
            guard let file else { return .init(provider: provider, outcome: .fallback(.missingWeights)) }
            guard hasMemory(for: model) else { return .init(provider: provider, outcome: .fallback(.lowMemory)) }
            guard hasSignals else { return .init(provider: provider, outcome: .fallback(.noSignals)) }
            let seconds = execution == .cpu ? 180 : (finalists.count <= 32 ? 26 : 110)
            report = await attempt(provider, input: counts, deadline: .seconds(seconds)) {
                try await AssistantInference.shared.rank(input, model: model, file: file, execution: execution,
                                                         metrics: metrics, packing: .detailed)
            }
        }
        report.input = ModelInput(candidates: metrics.snapshot.candidates, evidence: evidence, extraRatings: extraRatings.count)
        return report
    }

    private static func modelEvidence(_ signal: Signal, moods: [AssistantMovieMood] = []) -> AssistantEvidence {
        AssistantEvidence(movie: modelMovie(signal.item, favorite: signal.isFavorite, moods: moods), watched: signal.watchRank != nil,
                          rating: signal.rating, weight: signal.weight, reaction: signal.reaction,
                          confirmedMatch: signal.matchWeight > 0)
    }

    private static func profileSummary(for evidence: [Signal], counts: ModelInput) -> String {
        let preferences = genreWeights(for: evidence)
        let positive = preferences.filter { $0.value > 0 }.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.prefix(8).map(\.key)
        let negative = preferences.filter { $0.value < 0 }.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value
        }.prefix(5).map(\.key)
        return """
        Profile uses \(counts.favorites) saved favorites and \(counts.rated) personal ratings.
        Strong genre affinities: \(positive.joined(separator: ", ")). Low affinity: \(negative.joined(separator: ", ")).
        """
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

    private static func modelMovie(_ item: JellyfinItem, favorite: Bool? = nil, moods: [AssistantMovieMood] = [],
                                   requestedCredits: AssistantMovie.RequestedCredits = .init()) -> AssistantMovie {
        AssistantMovie(title: item.name, overview: item.overview, genres: genres(for: item), actors: actors(for: item),
                       year: item.productionYear, favorite: favorite ?? (item.userData?.isFavorite == true), moods: moods,
                       requestedCredits: requestedCredits)
    }

    static func hasMemory(for model: AssistantModel) -> Bool {
        #if targetEnvironment(simulator)
        true
        #else
        // Bonsai uses 32 KiB of FP16 KV storage per position, including on the CPU path.
        let headroom = model == .bonsai ? Int64(AssistantInference.bonsaiContextTokens) * 32 * 1_024 : 256 * 1_024 * 1_024
        return os_proc_available_memory() >= model.asset.bytes + headroom
        #endif
    }

    #if os(iOS)
    @Generable
    fileprivate struct Choice {
        @Guide(description: "The numeric ID of one movie in the candidate list.")
        let candidateID: Int
    }

    private static func chooseWithApple(_ model: SystemLanguageModel, ranking: AssistantRankingInput,
                                        counts: ModelInput, metrics: AssistantRunMetrics) async -> ModelReport {
        await attempt(.apple, input: counts, deadline: .seconds(counts.candidates <= 16 ? 12 : 85)) { @MainActor in
            let instructions = Instructions("Return one candidate ID from the supplied list.")
            let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 48)
            if #available(iOS 26.4, *) {
                let tokenize = metrics.begin(.tokenize)
                let schemaTokens = try await model.tokenCount(for: Choice.generationSchema)
                let instructionTokens = try await model.tokenCount(for: instructions)
                let budget = model.contextSize - schemaTokens - instructionTokens - 112
                let prompt = try await ranking.recommendationPrompt(contextBudget: budget,
                                                                    profileBudget: min(AssistantRecommendationLimits.profileTokens, budget / 2)) {
                    try await model.tokenCount(for: $0)
                }
                metrics.end(.tokenize, since: tokenize)
                guard let prompt else { return nil }
                metrics.ranking(candidates: prompt.candidates)
                metrics.pass(candidates: prompt.candidates, inputTokens: prompt.tokens)
                let session = LanguageModelSession(model: model, instructions: instructions)
                let choice = try await session.respond(to: prompt.text, generating: Choice.self, options: options).content.candidateID
                metrics.didReadPass()
                return (1...prompt.candidates).contains(choice) ? choice : nil
            }
            // Older versions have no public tokenizer for fitting the whole request in the system context.
            metrics.ranking(candidates: ranking.candidates.count)
            return try await ranking.rankInGroups(size: 16) { group in
                let session = LanguageModelSession(model: model, instructions: instructions)
                let prompt = group.prompt(overviewLimit: 110, historyOverviewLimit: 0, supplementalLimit: 900)
                metrics.pass(candidates: group.candidates.count)
                let result = try await session.respond(to: prompt, generating: Choice.self, options: options)
                    .content.candidateID
                metrics.didReadPass()
                return result
            }
        }
    }
    #endif
}

/// A live, profile-bound snapshot. Server metadata and vectors are published only after the last page validates.
nonisolated struct MobileAssistantServerIndex: Codable, Sendable {
    nonisolated struct Scope: Hashable, Sendable {
        let profile: ProfileKey
        let authorization: Data

        init(profile: ProfileKey, token: String, base: URL?) {
            self.profile = profile
            authorization = Data(SHA256.hash(data: Data("\(base?.absoluteString ?? "")\n\(token)".utf8)))
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.profile.serverID == rhs.profile.serverID && lhs.profile.userID == rhs.profile.userID
                && lhs.authorization == rhs.authorization
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(profile.serverID)
            hasher.combine(profile.userID)
            hasher.combine(authorization)
        }
    }

    struct Endpoint: APIEndpoint {
        let path = "/Mediaflow/v1/index"
        let method = HTTPMethod.get
        let bypassesResponseCache = true
        let revision: String?
        let after: String?
        let vectors: Bool
        var validation: String? = nil
        var queryItems: [URLQueryItem]? {
            [URLQueryItem(name: "vectors", value: vectors ? "true" : "false")]
                + [revision.map { URLQueryItem(name: "revision", value: $0) },
                   after.map { URLQueryItem(name: "after", value: $0) },
                   validation.map { URLQueryItem(name: "validation", value: $0) }].compactMap { $0 }
        }
    }

    struct Page: Decodable, Sendable {
        struct Row: Decodable, Sendable {
            let item: JellyfinItem
            let moods: [String]
            let vector: Data?
        }

        let schema, moodSchema, dimensions: Int
        let revision, serverId, userId, model, sha256, normalization: String
        let rows: [Row]
        let next: String?
        var validation: String? = nil
        var unchanged: Bool? = nil
        var compatible: Bool {
            schema == 1 && moodSchema == 2 && model == "harrier" && sha256 == AssistantModel.harrier.asset.sha256
                && dimensions == 640 && normalization == "movie-text-v1/eos-last-causal/l2-f32le"
        }

        func matches(_ profile: ProfileKey) -> Bool {
            func canonical(_ id: String) -> String { id.replacingOccurrences(of: "-", with: "").lowercased() }
            return compatible && canonical(serverId) == canonical(profile.serverID)
                && canonical(userId) == canonical(profile.userID)
        }
    }

    var id = UUID()
    var includesVectors = false
    private(set) var revision: String?
    private(set) var validation: String?
    private(set) var items: [JellyfinItem] = []
    private(set) var moods: [String: [AssistantMovieMood]] = [:]
    private(set) var vectorData: [String: Data] = [:]

    var vectors: [String: [Float]] { vectorData.compactMapValues(Self.vectorValues) }

    private static func vectorValues(_ data: Data) -> [Float]? {
        guard data.count == 640 * MemoryLayout<Float>.size else { return nil }
        var values = [Float](repeating: 0, count: 640)
        _ = values.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return values.allSatisfy(\.isFinite) ? values : nil
    }

    mutating func append(_ page: Page, profile: ProfileKey, after: String?, reusable: [String: Data] = [:]) throws {
        guard page.matches(profile), page.unchanged != true,
              !page.revision.isEmpty, revision == nil || revision == page.revision, page.rows.count <= 128,
              page.next == nil || (!page.rows.isEmpty && page.next == page.rows.last?.item.id)
        else { throw APIError.invalidResponse }
        var previous = after ?? ""
        for row in page.rows {
            let id = row.item.id
            let labels = row.moods.compactMap(AssistantMovieMood.init(rawValue:))
            guard id > previous, id.count == 32, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  row.item.type == .movie, row.moods.count <= 2,
                  labels.count == row.moods.count, labels.allSatisfy(\.isDetailed) else { throw APIError.invalidResponse }
            previous = id
            var item = row.item
            item.serverID = profile.serverID
            items.append(item)
            if !labels.isEmpty { moods[id] = labels }
            if let data = row.vector {
                guard let values = Self.vectorValues(data) else { throw APIError.invalidResponse }
                let norm = values.reduce(0.0) { $0 + Double($1) * Double($1) }
                guard (0.995...1.005).contains(norm) else { throw APIError.invalidResponse }
                vectorData[id] = data
            } else if let value = reusable[id] {
                vectorData[id] = value
            }
        }
        if revision == nil { validation = page.validation?.count == 64 ? page.validation : nil }
        else if validation != page.validation { validation = nil }
        revision = page.revision
    }
}

actor MobileMovieLibraryIndex {
    static let shared = MobileMovieLibraryIndex(
        directory: URL.cachesDirectory.appendingPathComponent("AssistantLibraryIndex", isDirectory: true)
    )

    private struct Row: Codable, Sendable {
        let textDigest: Data
        let vector: Data

        init(textDigest: Data, vector: [Float]) {
            self.textDigest = textDigest
            self.vector = vector.withUnsafeBytes { Data($0) }
        }

        var values: [Float]? {
            guard vector.count == 640 * MemoryLayout<Float>.stride else { return nil }
            var floats = [Float](repeating: 0, count: 640)
            _ = floats.withUnsafeMutableBytes { vector.copyBytes(to: $0) }
            return floats.allSatisfy(\.isFinite) ? floats : nil
        }
    }

    private struct Cache: Codable, Sendable {
        let format: String
        var complete: Bool
        var rows: [String: Row]
    }

    private struct MoodImport<Moods: Decodable & Sendable>: Decodable, Sendable {
        let version: Int
        let scope: String
        let movies: [String: Moods]
    }

    nonisolated let directory: URL
    nonisolated var catalogueDirectory: URL { directory.appendingPathComponent("Catalogues-v1", isDirectory: true) }
    nonisolated var matchesDirectory: URL { directory.appendingPathComponent("Matches-v1", isDirectory: true) }
    struct Catalogue: Codable, Sendable {
        let id: UUID
        let fetchedAt: Date
        let movies: [JellyfinItem]
    }

    struct ServerCatalogue: Sendable {
        let catalogue: Catalogue
        let index: MobileAssistantServerIndex
        let fromCache: Bool
    }

    private struct ServerRecord: Codable, Sendable {
        let format: String
        let authorization: Data
        let refreshedAt: Date
        let value: MobileAssistantServerIndex

        func catalogue(fromCache: Bool) -> ServerCatalogue {
            .init(catalogue: .init(id: value.id, fetchedAt: refreshedAt, movies: value.items),
                  index: value, fromCache: fromCache)
        }
    }

    private struct ServerRefresh: Sendable {
        let id: UUID
        let scope: MobileAssistantServerIndex.Scope
        let task: Task<ServerRecord?, Error>
    }

    typealias ServerLoader = @Sendable (Bool, MobileAssistantServerIndex?) async throws -> MobileAssistantServerIndex?

    private let buildVectors: (@Sendable ([AssistantMovie], URL) async throws -> [[Float]])?
    private var catalogue: (scope: String, value: Catalogue)?
    private var recentMatches: (scope: String, value: [MobileMovieRecommendations.SavedMatch])?
    private var refreshes: [String: Task<Catalogue, Error>] = [:]
    private var refreshAttempts: [String: Date] = [:]
    private var serverRecord: (scope: MobileAssistantServerIndex.Scope, value: ServerRecord?)?
    private var serverRefreshes: [String: ServerRefresh] = [:]
    private var serverAttempts: [MobileAssistantServerIndex.Scope: (time: Date, vectors: Bool)] = [:]
    private var serverUnavailableSince: [MobileAssistantServerIndex.Scope: Date] = [:]
    private var catalogueGeneration = UUID()
    private var recentVectors: (scope: String, cache: Cache)?
    private var prepared: (scope: String, catalogue: UUID, vectors: [String: [Float]])?
    private var updatingScopes = Set<String>()
    private var generation = UUID()
    private static let catalogueAge: TimeInterval = 15 * 60
    private static let catalogueRetryInterval: TimeInterval = 60
    static let serverValidationInterval: TimeInterval = 60
    // Include the weight digest and the document format used by AssistantMovie.indexText.
    private static let format = "1-" + AssistantModel.harrier.asset.sha256

    init(directory: URL, buildVectors: (@Sendable ([AssistantMovie], URL) async throws -> [[Float]])? = nil) {
        self.directory = directory
        self.buildVectors = buildVectors
    }

    func importedMoods(for profile: ProfileKey) -> MobileMovieRecommendations.MovieMoods {
        #if DEBUG
        let file = url(for: profile).deletingPathExtension()
        let detailedFile = catalogueDirectory.appendingPathComponent(file.lastPathComponent).appendingPathExtension("moods-v2.json")
        let decoder = JSONDecoder()
        if let data = try? Data(contentsOf: detailedFile),
           let snapshot = try? decoder.decode(MoodImport<[AssistantMovieMood]>.self, from: data),
           snapshot.version == 2, snapshot.scope == file.lastPathComponent {
            return snapshot.movies.compactMapValues { moods in
                let labels = Array(moods.filter(\.isDetailed).prefix(2))
                return labels.isEmpty ? nil : labels
            }
        }
        guard let data = try? Data(contentsOf: file.appendingPathExtension("moods.json")),
              let snapshot = try? decoder.decode(MoodImport<AssistantMovieMood>.self, from: data),
              snapshot.version == 1, snapshot.scope == file.lastPathComponent else { return [:] }
        return snapshot.movies.compactMapValues { mood in mood == .unknown ? nil : [mood] }
        #else
        return [:]
        #endif
    }

    func savedMatches(for profile: ProfileKey) -> [MobileMovieRecommendations.SavedMatch] {
        let scope = Self.scope(for: profile)
        if let recentMatches, recentMatches.scope == scope { return recentMatches.value }
        let file = matchesDirectory.appendingPathComponent(url(for: profile).lastPathComponent)
        let matches = (try? Data(contentsOf: file)).flatMap {
            try? PropertyListDecoder().decode([MobileMovieRecommendations.SavedMatch].self, from: $0)
        } ?? []
        recentMatches = (scope, matches)
        return matches
    }

    func cachedMovies(for profile: ProfileKey) -> Catalogue? {
        let scope = Self.scope(for: profile)
        if let catalogue, catalogue.scope == scope { return catalogue.value }
        guard let data = try? Data(contentsOf: catalogueURL(for: profile)),
              let value = try? PropertyListDecoder().decode(Catalogue.self, from: data) else { return nil }
        catalogue = (scope, value)
        return value
    }

    func cacheMovies(_ movies: [JellyfinItem], for profile: ProfileKey, now: Date = .now) -> Catalogue {
        let value = Catalogue(id: UUID(), fetchedAt: now, movies: movies)
        catalogue = (Self.scope(for: profile), value)
        try? Self.write(value, to: catalogueURL(for: profile))
        return value
    }

    func movies(for profile: ProfileKey, now: Date = .now,
                load: @escaping @Sendable () async throws -> [JellyfinItem]) async throws -> (Catalogue, fromCache: Bool) {
        try Task.checkCancellation()
        if let cached = cachedMovies(for: profile) {
            let age = now.timeIntervalSince(cached.fetchedAt)
            let lastAttempt = refreshAttempts[Self.scope(for: profile)].map { now.timeIntervalSince($0) } ?? .infinity
            if (age < 0 || age >= Self.catalogueAge), lastAttempt < 0 || lastAttempt >= Self.catalogueRetryInterval {
                _ = refreshCatalogue(for: profile, now: now, load: load)
            }
            return (cached, true)
        }
        let refreshed = try await refreshCatalogue(for: profile, now: now, load: load).value
        try Task.checkCancellation()
        return (refreshed, false)
    }

    private func refreshCatalogue(for profile: ProfileKey, now: Date,
                                  load: @escaping @Sendable () async throws -> [JellyfinItem]) -> Task<Catalogue, Error> {
        let scope = Self.scope(for: profile)
        if let refresh = refreshes[scope] { return refresh }
        refreshAttempts[scope] = now
        let revision = catalogueGeneration
        let task = Task { [self] in
            defer { if revision == catalogueGeneration { refreshes[scope] = nil } }
            let movies = try await load()
            try Task.checkCancellation()
            guard revision == catalogueGeneration else { throw CancellationError() }
            return cacheMovies(movies, for: profile)
        }
        refreshes[scope] = task
        return task
    }

    func serverIndex(for scope: MobileAssistantServerIndex.Scope, vectors: Bool, now: Date = .now,
                     load: @escaping ServerLoader) async throws -> ServerCatalogue? {
        try Task.checkCancellation()
        let profileID = Self.scope(for: scope.profile)
        if let old = serverRefreshes[profileID], old.scope != scope {
            old.task.cancel()
            serverRefreshes[profileID] = nil
        }

        let cached = readServerIndex(for: scope)
        let includeVectors = vectors || cached?.value.includesVectors == true
        if let cached {
            let age = now.timeIntervalSince(cached.refreshedAt)
            let interval = cached.value.validation == nil ? Self.catalogueAge : Self.serverValidationInterval
            let needsVectors = includeVectors && !cached.value.includesVectors
            let last = serverAttempts[scope]
            let retryAfter = last.map { now.timeIntervalSince($0.time) } ?? .infinity
            if (needsVectors || age < 0 || age >= interval),
               last?.vectors != includeVectors || retryAfter < 0 || retryAfter >= Self.catalogueRetryInterval {
                _ = refreshServerIndex(for: scope, vectors: includeVectors, cached: cached, now: now, load: load)
            }
            return cached.catalogue(fromCache: true)
        }

        if let unavailable = serverUnavailableSince[scope],
           (0..<Self.catalogueRetryInterval).contains(now.timeIntervalSince(unavailable)) { return nil }
        do {
            let task = refreshServerIndex(for: scope, vectors: includeVectors, cached: nil, now: now, load: load)
            guard let result = try await task.value else { return nil }
            try Task.checkCancellation()
            // A search can join a metadata-only request started before the index was selected.
            if vectors, !result.value.includesVectors {
                _ = refreshServerIndex(for: scope, vectors: true, cached: result, now: now, load: load)
            }
            return result.catalogue(fromCache: false)
        } catch APIError.httpError(statusCode: 409, data: _), APIError.httpError(statusCode: 503, data: _) {
            try Task.checkCancellation()
            return nil
        }
    }

    private func readServerIndex(for scope: MobileAssistantServerIndex.Scope) -> ServerRecord? {
        if let serverRecord, serverRecord.scope == scope { return serverRecord.value }
        let url = serverIndexURL(for: scope.profile)
        let record = (try? Data(contentsOf: url)).flatMap {
            try? PropertyListDecoder().decode(ServerRecord.self, from: $0)
        }.flatMap { record in
            record.format == Self.format && record.authorization == scope.authorization ? record : nil
        }
        serverRecord = (scope, record)
        return record
    }

    private func refreshServerIndex(for scope: MobileAssistantServerIndex.Scope, vectors: Bool,
                                    cached: ServerRecord?, now: Date, load: @escaping ServerLoader) -> Task<ServerRecord?, Error> {
        let profile = scope.profile
        let profileID = Self.scope(for: profile)
        if let refresh = serverRefreshes[profileID], refresh.scope == scope { return refresh.task }
        let id = UUID()
        serverAttempts[scope] = (now, vectors)
        let task = Task<ServerRecord?, Error>(priority: cached == nil ? nil : .utility) { [self] in
            defer { if serverRefreshes[profileID]?.id == id { serverRefreshes[profileID] = nil } }
            do {
                let result = try await AsyncSemaphore.Lane.$requestContext.withValue(
                    cached == nil ? AsyncSemaphore.Lane.requestContext : .background
                ) {
                    try await load(vectors, cached?.value)
                }
                try Task.checkCancellation()
                guard serverRefreshes[profileID]?.id == id else { throw CancellationError() }

                let refreshedAt = max(now, .now)
                serverAttempts[scope] = (refreshedAt, vectors)
                guard let result else {
                    serverUnavailableSince[scope] = refreshedAt
                    discardServerIndex(for: scope)
                    return nil
                }
                serverUnavailableSince[scope] = nil
                let record = ServerRecord(format: Self.format, authorization: scope.authorization,
                                          refreshedAt: refreshedAt, value: result)
                serverRecord = (scope, record)
                if result.id != cached?.value.id {
                    try? Self.write(record, to: serverIndexURL(for: profile))
                }
                return record
            } catch {
                if serverRefreshes[profileID]?.id == id, !(error is CancellationError) {
                    serverAttempts[scope] = (max(now, .now), vectors)
                    if (error as? APIError)?.isUnauthorized == true { discardServerIndex(for: scope) }
                }
                throw error
            }
        }
        serverRefreshes[profileID] = .init(id: id, scope: scope, task: task)
        return task
    }

    private func discardServerIndex(for scope: MobileAssistantServerIndex.Scope) {
        serverRecord = (scope, nil)
        try? FileManager.default.removeItem(at: serverIndexURL(for: scope.profile))
    }

    func preparedVectors(for profile: ProfileKey, catalogue: UUID) -> [String: [Float]]? {
        guard let prepared, prepared.scope == Self.scope(for: profile), prepared.catalogue == catalogue else { return nil }
        return prepared.vectors
    }

    func hasCompleteIndex(for profile: ProfileKey) -> Bool { read(profile).complete }

    func vectors(for profile: ProfileKey, movies: [(String, AssistantMovie)], file: URL, catalogue: UUID? = nil,
                 execution: AssistantExecution = .accelerated, metrics: AssistantRunMetrics? = nil,
                 supplied: [String: [Float]] = [:]) async throws -> [String: [Float]] {
        let scope = Self.scope(for: profile)
        while updatingScopes.contains(scope) { try await Task.sleep(for: .milliseconds(25)) }
        try Task.checkCancellation()
        if let catalogue, let cached = preparedVectors(for: profile, catalogue: catalogue) {
            metrics?.index(vectors: cached.count)
            return cached
        }
        updatingScopes.insert(scope)
        defer { updatingScopes.remove(scope) }
        let revision = generation
        let cacheStart = metrics?.begin(.indexCache)
        var cache = read(profile)
        let ids = Set(movies.map { $0.0 })
        let removed = cache.rows.keys.contains { !ids.contains($0) }
        cache.rows = cache.rows.filter { ids.contains($0.key) }
        let pending = movies.compactMap { id, movie -> (String, AssistantMovie, Data)? in
            guard supplied[id] == nil else { return nil }
            let digest = Data(SHA256.hash(data: Data(movie.indexText.utf8)))
            guard cache.rows[id]?.textDigest != digest || cache.rows[id]?.values == nil else { return nil }
            // A stale vector must not be used for a changed film, even on an interrupted build.
            cache.rows[id] = nil
            return (id, movie, digest)
        }
        if let cacheStart { metrics?.end(.indexCache, since: cacheStart) }
        if !pending.isEmpty {
            let documents = pending.map { $0.1 }
            let newVectors: [[Float]]
            if let buildVectors {
                newVectors = try await buildVectors(documents, file)
            } else {
                newVectors = try await AssistantInference.shared.libraryVectors(for: documents, file: file,
                                                                                execution: execution, metrics: metrics)
            }
            guard revision == generation else { throw CancellationError() }
            for (movie, vector) in zip(pending, newVectors) {
                cache.rows[movie.0] = Row(textDigest: movie.2, vector: vector)
            }
        }
        let complete = cache.rows.count == ids.count
        if removed || !pending.isEmpty || cache.complete != complete {
            let saveStart = metrics?.begin(.indexSave)
            cache.complete = complete
            write(cache, for: profile)
            if let saveStart { metrics?.end(.indexSave, since: saveStart) }
        }
        try Task.checkCancellation()
        let vectors = cache.rows.compactMapValues(\.values).merging(supplied) { _, server in server }
        if vectors.count == ids.count, let catalogue { prepared = (scope, catalogue, vectors) }
        metrics?.index(vectors: vectors.count)
        return vectors
    }

    func removeCachedVectors() {
        discardVectors()
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "plist" { try? FileManager.default.removeItem(at: file) }
    }

    func clearCaches() throws {
        catalogueGeneration = UUID()
        for task in refreshes.values { task.cancel() }
        refreshes.removeAll()
        refreshAttempts.removeAll()
        catalogue = nil
        for refresh in serverRefreshes.values { refresh.task.cancel() }
        serverRefreshes.removeAll()
        serverAttempts.removeAll()
        serverUnavailableSince.removeAll()
        serverRecord = nil
        recentMatches = nil
        discardVectors()
        do {
            try FileManager.default.removeItem(at: directory)
        } catch CocoaError.fileNoSuchFile {
        }
    }

    private func discardVectors() {
        generation = UUID()
        recentVectors = nil
        prepared = nil
    }

    private func read(_ profile: ProfileKey) -> Cache {
        if let recentVectors, recentVectors.scope == Self.scope(for: profile) { return recentVectors.cache }
        if let data = try? Data(contentsOf: url(for: profile)),
           let cache = try? PropertyListDecoder().decode(Cache.self, from: data), cache.format == Self.format {
            recentVectors = (Self.scope(for: profile), cache)
            return cache
        }
        return Cache(format: Self.format, complete: false, rows: [:])
    }

    private func write(_ cache: Cache, for profile: ProfileKey) {
        recentVectors = (Self.scope(for: profile), cache)
        try? Self.write(cache, to: url(for: profile))
    }

    private static func write<Value: Encodable>(_ value: Value, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    private func catalogueURL(for profile: ProfileKey) -> URL {
        catalogueDirectory.appendingPathComponent(url(for: profile).lastPathComponent)
    }

    private func serverIndexURL(for profile: ProfileKey) -> URL {
        catalogueURL(for: profile).deletingPathExtension().appendingPathExtension("server-v1.plist")
    }

    private func url(for profile: ProfileKey) -> URL {
        let scope = Data(Self.scope(for: profile).utf8)
        let name = SHA256.hash(data: scope).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name).appendingPathExtension("plist")
    }

    private static func scope(for profile: ProfileKey) -> String { "\(profile.serverID):\(profile.userID)" }
}

@MainActor
final class MobileAssistantPreparation {
    struct Session: Equatable {
        let profile: ProfileKey
        let token: String
    }

    typealias Loader = @MainActor () async throws -> MobileMovieRecommendations.PreparedProfile

    private var session: Session?
    private var preparation: (id: UUID, task: Task<MobileMovieRecommendations.PreparedProfile, Error>)?
    private var warmup: Task<Void, Never>?
    private var didPrepareOnHome = false
    private(set) var isClearing = false

    func synchronize(profile: ProfileKey?) {
        if session?.profile != profile { useSession(nil) }
    }

    func prepareOnHome(for session: Session, rankingModel: (model: AssistantModel, file: URL)?, load: @escaping Loader) {
        guard !isClearing else { return }
        useSession(session)
        guard !didPrepareOnHome else { return }
        didPrepareOnHome = true
        let preferences = preferences(for: session, load: load)
        guard let rankingModel else { return }
        warmup = Task(priority: .utility) {
            do {
                let profile = try await preferences.value
                try Task.checkCancellation()
                guard !profile.history.isEmpty || !profile.favoriteActors.isEmpty || !profile.extraRatings.isEmpty || !profile.reviewNotes.isEmpty else { return }
                try await AssistantInference.shared.prepareRankingProfile(profile.rankingInput, model: rankingModel.model,
                                                                         file: rankingModel.file)
            } catch is CancellationError {
            } catch {
                LogTap.shared.note("[HomeAssistant] Profile preparation failed")
            }
        }
    }

    func preferences(for session: Session, load: @escaping Loader) -> Task<MobileMovieRecommendations.PreparedProfile, Error> {
        useSession(session)
        if let preparation { return preparation.task }
        let id = UUID()
        let task = Task(priority: .utility) { [weak self] in
            do {
                let preferences = try await load()
                try Task.checkCancellation()
                return preferences
            } catch {
                if self?.preparation?.id == id { self?.preparation = nil }
                throw error
            }
        }
        preparation = (id, task)
        return task
    }

    func clearCaches(for session: Session?) async throws {
        guard !isClearing else { return }
        isClearing = true
        useSession(session)
        discardWork()
        didPrepareOnHome = true
        defer { isClearing = false }

        var indexError: Error?
        do { try await MobileMovieLibraryIndex.shared.clearCaches() }
        catch { indexError = error }
        try await AssistantInference.shared.clearCaches()
        if let indexError { throw indexError }
    }

    private func useSession(_ session: Session?) {
        guard session != self.session else { return }
        discardWork()
        self.session = session
        didPrepareOnHome = false
    }

    private func discardWork() {
        preparation?.task.cancel()
        preparation = nil
        warmup?.cancel()
        warmup = nil
    }
}

@MainActor
@Observable
final class MobileAssistantSearch {
    typealias Loader = @MainActor (
        [MobileMovieRecommendations.Feedback], [JellyfinItem], AssistantViewingRequest, AssistantExecution, AssistantRunMetrics,
        @MainActor (Bool) -> Void
    ) async throws -> MobileMovieRecommendations.Batch

    private struct Request {
        let id = UUID()
        let load: Loader
        let acceptsBackgroundCPU: Bool
        let viewingRequest: AssistantViewingRequest
    }

    private(set) var profile: ProfileKey?
    private(set) var result: MobileMovieRecommendations.Batch?
    private(set) var showsCard = false
    private(set) var searching = false
    private(set) var paused = false
    private(set) var buildingIndex = false
    private(set) var messageKey: String?
    private(set) var metrics: AssistantRunMetrics?
    private(set) var viewingRequest = AssistantViewingRequest()
    private var feedback: [MobileMovieRecommendations.Feedback] = []
    private var shown: [JellyfinItem] = []
    private var modelRevision: UUID?
    @ObservationIgnored private var request: Request?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var attempt: UUID?
    @ObservationIgnored private var execution: AssistantExecution?
    @ObservationIgnored private var sampling: Task<Void, Never>?
    @ObservationIgnored private var assertion: UIBackgroundTaskIdentifier = .invalid

    var suggestion: JellyfinItem? { showsCard ? result?.items.first : nil }
    var canReset: Bool { !feedback.isEmpty || !shown.isEmpty }

    func synchronize(profile: ProfileKey?, modelRevision: UUID) {
        guard self.profile != profile || self.modelRevision != modelRevision else { return }
        cancel()
        if self.profile != profile { viewingRequest = .init() }
        self.profile = profile
        self.modelRevision = modelRevision
        result = nil
        metrics = nil
        showsCard = false
        feedback = []
        shown = []
        messageKey = nil
    }

    func start(for profile: ProfileKey, load: @escaping Loader) {
        let models = AssistantModelStore.shared
        synchronize(profile: profile, modelRevision: models.revision)
        guard request == nil else { return }
        let request = Request(load: load, acceptsBackgroundCPU: models.selected != nil, viewingRequest: viewingRequest)
        self.request = request
        let metrics = AssistantRunMetrics(measuresResources: models.showsSearchDiagnostics)
        self.metrics = metrics
        result = nil
        showsCard = false
        searching = true
        messageKey = nil
        sampling = Task {
            while !Task.isCancelled {
                metrics.sample()
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        beginBackgroundTime(for: request)
        launch(.accelerated)
    }

    func submit(_ viewingRequest: AssistantViewingRequest, for profile: ProfileKey, load: @escaping Loader) {
        synchronize(profile: profile, modelRevision: AssistantModelStore.shared.revision)
        if self.viewingRequest != viewingRequest {
            cancel()
            self.viewingRequest = viewingRequest
            feedback = []
            shown = []
        }
        start(for: profile, load: load)
    }

    func react(_ reaction: AssistantReaction, to item: JellyfinItem, for profile: ProfileKey, load: @escaping Loader) {
        guard self.profile == profile, suggestion?.originKey == item.originKey, request == nil else { return }
        feedback.removeAll { $0.item.originKey == item.originKey }
        feedback.insert(.init(item: item, reaction: reaction), at: 0)
        start(for: profile, load: load)
    }

    func reset(for profile: ProfileKey, load: @escaping Loader) {
        guard self.profile == profile, request == nil else { return }
        feedback = []
        shown = []
        start(for: profile, load: load)
    }

    func closeCard() { showsCard = false }

    func willResignActive() {
        guard let request else { return }
        if execution == .accelerated { pauseAttempt() }
        beginBackgroundTime(for: request)
    }

    func didEnterBackground() {
        guard request?.acceptsBackgroundCPU == true, assertion != .invalid else { return }
        launch(.cpu)
    }

    func didBecomeActive() {
        guard let request else { return }
        beginBackgroundTime(for: request)
        if work == nil { launch(.accelerated) }
    }

    private func beginBackgroundTime(for request: Request) {
        guard request.acceptsBackgroundCPU, assertion == .invalid else { return }
        let id = request.id
        assertion = UIApplication.shared.beginBackgroundTask(withName: "Mediaflow assistant") { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.request?.id == id else { return }
                if UIApplication.shared.applicationState == .background { self.pauseAttempt() }
                self.endAssertion()
            }
        }
    }

    private func pauseAttempt() {
        guard request != nil else { return }
        attempt = nil
        work?.cancel()
        work = nil
        execution = nil
        paused = true
        buildingIndex = false
    }

    private func launch(_ execution: AssistantExecution) {
        guard let request, let metrics, work == nil else { return }
        let id = UUID()
        attempt = id
        self.execution = execution
        paused = false
        let feedback = self.feedback
        let shown = self.shown
        work = Task { [weak self] in
            do {
                let result = try await request.load(feedback, shown, request.viewingRequest, execution, metrics) {
                    if self?.attempt == id { self?.buildingIndex = $0 }
                }
                guard !Task.isCancelled, let self, self.attempt == id else { return }
                self.result = result
                if let item = result.items.first {
                    self.shown.append(item)
                    self.showsCard = true
                } else {
                    self.messageKey = self.canReset ? "home.mobile.assistant.feedback.empty" : "home.mobile.assistant.empty"
                }
                self.finish()
            } catch {
                guard let self, self.attempt == id else { return }
                self.messageKey = error is CancellationError ? nil : "home.mobile.assistant.failed"
                self.finish()
            }
        }
    }

    fileprivate func cancel() {
        attempt = nil
        work?.cancel()
        finish()
    }

    private func finish() {
        work = nil
        attempt = nil
        request = nil
        execution = nil
        searching = false
        paused = false
        buildingIndex = false
        sampling?.cancel()
        sampling = nil
        metrics?.finish()
        endAssertion()
    }

    private func endAssertion() {
        guard assertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(assertion)
        assertion = .invalid
    }
}

extension DependencyContainer {
    func maintainMovieAssistant(for profile: ProfileKey) async {
        while !Task.isCancelled, let (identity, recommendations) = try? movieAssistantContext(for: profile) {
            let models = AssistantModelStore.shared
            let indexFile = assistantIndexFile(models)
            let rankingModel: (AssistantModel, URL)? = if let model = models.selected, model.supportsProfileCache,
                MobileMovieRecommendations.hasMemory(for: model), let file = models.installedURL(for: model) {
                (model, file)
            } else { nil }
            mobileAssistantPreparation.prepareOnHome(for: identity, rankingModel: rankingModel,
                load: assistantPreferences(identity, recommendations, vectors: indexFile != nil))
            _ = try? await recommendations.pluginCatalogue(vectors: indexFile != nil)
            try? await Task.sleep(for: .seconds(MobileMovieLibraryIndex.serverValidationInterval))
        }
    }

    func clearAssistantCachedData() async throws {
        let identity = appState?.profileKey.flatMap { try? movieAssistantContext(for: $0).0 }
        mobileAssistantSearch.cancel()
        mobileAssistantSearch.closeCard()
        try await mobileAssistantPreparation.clearCaches(for: identity)
    }

    func mobileMovieSuggestions(for profile: ProfileKey, jellyfinRecommendations: [JellyfinItem],
                                feedback: [MobileMovieRecommendations.Feedback], alreadyShown: [JellyfinItem],
                                viewingRequest: AssistantViewingRequest, execution: AssistantExecution, metrics: AssistantRunMetrics,
                                onBuildingIndex: @MainActor (Bool) -> Void) async throws -> MobileMovieRecommendations.Batch {
        let (identity, recommendations) = try movieAssistantContext(for: profile)
        let models = AssistantModelStore.shared
        let revision = models.revision
        let engine: MobileMovieRecommendations.Engine = models.selected.map {
            .local($0, models.installedURL(for: $0))
        } ?? .automatic
        let indexFile = assistantIndexFile(models)
        let preferences = mobileAssistantPreparation.preferences(for: identity,
            load: assistantPreferences(identity, recommendations, vectors: indexFile != nil))
        let results = try await recommendations.load(preparedProfile: preferences, engine: engine, indexFile: indexFile,
                                                      jellyfinRecommendations: jellyfinRecommendations, feedback: feedback,
                                                      alreadyShown: alreadyShown, execution: execution, metrics: metrics, viewingRequest: viewingRequest,
                                                      onBuildingIndex: onBuildingIndex)
        guard isCurrentAssistantSession(identity), models.revision == revision else {
            throw CancellationError()
        }
        return results
    }

    private func movieAssistantContext(for profile: ProfileKey) throws -> (MobileAssistantPreparation.Session, MobileMovieRecommendations) {
        guard !mobileAssistantPreparation.isClearing,
              isActiveProfile(ProfileRef(serverID: profile.serverID, userID: profile.userID)) else { throw CancellationError() }
        let client = boundJellyfinClient()
        guard let token = client.accessToken, !token.isEmpty else { throw APIError.unauthorized(message: nil) }
        client.sessionIsStillCurrent = { [weak self] in
            self?.isCurrentAssistantSession(.init(profile: profile, token: token)) == true
        }
        return (.init(profile: profile, token: token), .init(profile: profile, library: JellyfinLibraryService(client: client)))
    }

    private func assistantIndexFile(_ models: AssistantModelStore) -> URL? {
        guard let model = models.selectedIndex, MobileMovieRecommendations.hasMemory(for: model) else { return nil }
        return models.installedURL(for: model)
    }

    private func assistantPreferences(_ identity: MobileAssistantPreparation.Session,
                                      _ recommendations: MobileMovieRecommendations, vectors: Bool) -> MobileAssistantPreparation.Loader {
        let session = sessionRegistry.active
        return { [weak self] in
            let profile = try await recommendations.prepareProfile(session: session, vectors: vectors)
            guard self?.isCurrentAssistantSession(identity) == true else { throw CancellationError() }
            return profile
        }
    }

    private func isCurrentAssistantSession(_ session: MobileAssistantPreparation.Session) -> Bool {
        let profile = session.profile
        return isActiveProfile(ProfileRef(serverID: profile.serverID, userID: profile.userID))
            && jellyfinClient.accessToken == session.token
    }
}
#endif
