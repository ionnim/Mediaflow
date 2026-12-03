import Foundation
import Testing
@testable import Sodalite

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

    private func movie(_ id: String, genre: String = "Drama", position: Int64 = 0) -> JellyfinItem {
        var item = JellyfinItem(id: id, name: id, type: .movie, genres: [genre])
        item.userData = UserItemData(playbackPositionTicks: position, playCount: 0, isFavorite: false,
                                     played: false, unplayedItemCount: nil, playedPercentage: nil, lastPlayedDate: nil)
        return item
    }

    private func movieWithProviderIDs(_ id: String, played: Bool = false,
                                      providerIDs: [String: String]) throws -> JellyfinItem {
        let data = try JSONSerialization.data(withJSONObject: [
            "Id": id, "Name": id, "Type": "Movie", "UserData": ["Played": played], "ProviderIds": providerIDs,
        ])
        return try JSONDecoder().decode(JellyfinItem.self, from: data)
    }
}
