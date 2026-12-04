import Foundation
import MediaflowAI
import Testing
@testable import Mediaflow

@MainActor
struct MobileMovieRecommendationsTests {
    @Test func metadataUsesFavoritesRatingsAndGenresAcrossLanguages() {
        let history: [MobileMovieRecommendations.Signal] = [
            .init(item: movie("favorite", genre: "Научная фантастика"), watchRank: 0, isFavorite: true, rating: 9),
            .init(item: movie("low-rated", genre: "Криминал"), watchRank: 1, isFavorite: false, rating: 2),
        ]
        let candidates = [movie("crime", genre: "Crime"), movie("drama", genre: "Drama"),
                          movie("space", genre: "Sci-Fi")]
        let weights = MobileMovieRecommendations.genreWeights(for: history)
        let result = MobileMovieRecommendations.rankedMovies(candidates, weights: weights, watched: [])
        #expect(result.map(\.id) == ["space", "drama", "crime"])
    }

    @Test func excludesWatchedResumableVirtualAndDuplicateMovies() throws {
        let watched = try movieWithProviderIDs("watched", played: true, providerIDs: ["Imdb": "tt001"])
        let watchedCopy = try movieWithProviderIDs("watched-copy", providerIDs: ["Tmdb": "111", "Imdb": "tt001"])
        let fresh = try movieWithProviderIDs("fresh", providerIDs: ["Tmdb": "222", "Imdb": "tt002"])
        let freshCopy = try movieWithProviderIDs("fresh-copy", providerIDs: ["Imdb": "tt002"])
        var virtual = movie("virtual")
        virtual.locationType = "Virtual"
        let series = JellyfinItem(seriesStub: "series", name: "Series")

        let result = MobileMovieRecommendations.rankedMovies(
            [watched, watchedCopy, movie("resumable", position: 100), virtual, fresh, freshCopy, series],
            weights: [:], watched: [watched]
        )
        #expect(result.map(\.id) == ["fresh"])
    }

    @Test func onlyAcceptsNumberedCandidatesAndOtherwiseKeepsMetadataOrder() {
        let candidates = [movie("first"), movie("second"), movie("third")]
        #expect(MobileMovieRecommendations.prioritize(3, in: candidates).map(\.id) == ["third", "first", "second"])
        for invalid: Int? in [nil, 0, Int.min, 4] {
            #expect(MobileMovieRecommendations.prioritize(invalid, in: candidates).map(\.id) == candidates.map(\.id))
        }
    }

    @Test func jellyfinSuggestionsContributeOnlyEligibleMovies() throws {
        let watched = try movieWithProviderIDs("old", played: true, providerIDs: ["Imdb": "tt111"])
        let duplicate = try movieWithProviderIDs("recommended-copy", providerIDs: ["Imdb": "tt111"])
        let eligible = movie("recommended")
        let result = MobileMovieRecommendations.rankedMovies(
            [movie("new"), movie("started", position: 100), duplicate, eligible], weights: [:], watched: [watched],
            suggestedIDs: ["recommended", "recommended-copy", "started"]
        )
        #expect(result.map(\.id) == ["recommended", "new"])
    }

    @Test func currentReactionsOverrideAnItemsHistoryAndExcludeRejectedCopies() throws {
        let animation = try movieWithProviderIDs("rejected", providerIDs: ["Imdb": "tt987"], genre: "Animation")
        let copy = try movieWithProviderIDs("rejected-copy", providerIDs: ["Imdb": "tt987"])
        let liked = movie("liked", genre: "Drama")
        let reactions: [MobileMovieRecommendations.Feedback] = [
            .init(item: animation, reaction: .dislike), .init(item: liked, reaction: .like),
        ]
        let history: [MobileMovieRecommendations.Signal] = [
            .init(item: animation, watchRank: 0, isFavorite: true, rating: 10),
        ]

        let signals = MobileMovieRecommendations.applying(reactions, to: history)
        let weights = MobileMovieRecommendations.genreWeights(for: signals)
        let result = MobileMovieRecommendations.rankedMovies(
            [animation, copy, movie("other-cartoon", genre: "Animation"), movie("new-drama")],
            weights: weights, watched: [], disliked: [animation]
        )

        #expect(signals.count == 2)
        #expect(signals.first?.rating == 10)
        #expect(signals.first?.reaction == .dislike)
        #expect((weights["Animation"] ?? 0) < 0)
        #expect((weights["Drama"] ?? 0) > 0)
        #expect(result.map(\.id) == ["new-drama", "other-cartoon"])
    }

    @Test func reportsOneModelSelectionAndMetadataForTheOtherCards() {
        let candidates = (1...12).map { movie("film-\($0)") }
        let evidence = [MobileMovieRecommendations.Signal(item: movie("rated"), watchRank: 1,
                                                          isFavorite: true, rating: 9, reaction: .like)]
        let input = MobileMovieRecommendations.ModelInput(candidates: candidates.count, evidence: evidence)
        let batch = MobileMovieRecommendations.Batch(candidates: candidates, jellyfinIDs: ["film-12", "filtered"],
            model: .init(provider: .local(.embedding), outcome: .selected(12), input: input), elapsed: .milliseconds(500))

        #expect(batch.candidateCount == 12)
        #expect(batch.jellyfinCandidateCount == 1)
        #expect(batch.items.count == 8)
        #expect(batch.items.first?.id == "film-12")
        #expect(batch.modelUsed(forCardAt: 0) == .local(.embedding))
        #expect(batch.modelUsed(forCardAt: 1) == nil)
        #expect(batch.modelUsed(forCardAt: 8) == nil)
        #expect(batch.model.input?.candidates == 12)
        #expect(batch.model.input?.history == 1)
        #expect(batch.model.input?.watched == 1)
        #expect(batch.model.input?.favorites == 1)
        #expect(batch.model.input?.rated == 1)
        #expect(batch.model.input?.reactions == 1)
    }

    @Test func reportsMissingWeightsWithNoModelInputAndKeepsMetadataOrder() async {
        let candidates = [movie("first"), movie("second")]
        let report = await MobileMovieRecommendations.choose(engine: .local(.qwen, nil), candidates: candidates, signals: [])
        let batch = MobileMovieRecommendations.Batch(candidates: candidates, jellyfinIDs: [], model: report, elapsed: .zero)
        guard case .fallback(.missingWeights) = report.outcome else {
            Issue.record("Expected the metadata fallback for missing weights")
            return
        }
        #expect(report.input == nil)
        #expect(batch.items.map(\.id) == ["first", "second"])
        #expect(batch.modelUsed(forCardAt: 0) == nil)
    }

    private func movie(_ id: String, genre: String = "Drama", position: Int64 = 0) -> JellyfinItem {
        var item = JellyfinItem(id: id, name: id, type: .movie, genres: [genre])
        item.userData = UserItemData(playbackPositionTicks: position, playCount: 0, isFavorite: false,
                                     played: false, unplayedItemCount: nil, playedPercentage: nil, lastPlayedDate: nil)
        return item
    }

    private func movieWithProviderIDs(_ id: String, played: Bool = false,
                                      providerIDs: [String: String], genre: String = "Drama") throws -> JellyfinItem {
        let data = try JSONSerialization.data(withJSONObject: [
            "Id": id, "Name": id, "Type": "Movie", "Genres": [genre],
            "UserData": ["Played": played], "ProviderIds": providerIDs,
        ])
        return try JSONDecoder().decode(JellyfinItem.self, from: data)
    }
}
