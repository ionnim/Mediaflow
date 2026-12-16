import Foundation
import Testing
@testable import Mediaflow

/// What each banner mode asks the server for. Recently Added showed titles the viewer had already
/// watched, which made the banner look stale (upstream #246).
struct HomeHeroQueryTests {

    @Test(arguments: HomeHeroMode.allCases, [false, true])
    func everyModeRequestsOnlyMovies(mode: HomeHeroMode, mobile: Bool) {
        #expect(HomeViewModel.heroQuery(mode, mobile: mobile).includeItemTypes == [.movie])
    }

    @Test(arguments: HomeHeroMode.allCases.filter { $0 != .off })
    func everyContentModeDiscardsSeriesAndEpisodes(mode: HomeHeroMode) throws {
        let movie = try item(#"{"Id":"m","Name":"Movie","Type":"Movie"}"#)
        let series = try item(#"{"Id":"s","Name":"Series","Type":"Series"}"#)
        let episode = try item(#"{"Id":"e","Name":"Episode","Type":"Episode"}"#)
        #expect(HomeViewModel.orderHeroCandidates([[series], [episode, movie]], mode: mode).map(\.id) == ["m"])
        #expect(HomeViewModel.orderHeroCandidates([[series, episode]], mode: mode).isEmpty)
    }

    @Test func recentlyAddedSkipsWatchedTitles() {
        let query = HomeViewModel.heroQuery(.recentlyAdded)
        #expect(query.filters == ["IsUnplayed"])
        #expect(query.sortBy == "DateCreated")
        #expect(query.sortOrder == "Descending")
    }

    @Test func discoverSkipsWatchedTitles() {
        #expect(HomeViewModel.heroQuery(.discover).filters == ["IsUnplayed"])
    }

    /// A favourite stays in the banner after it was watched, that is why it is a favourite.
    @Test func favoritesKeepWatchedTitles() {
        let query = HomeViewModel.heroQuery(.favorites)
        #expect(query.filters == nil || query.filters?.isEmpty == true)
        #expect(query.isFavorite == true)
    }

    @Test func topUnwatchedRanksMoviesByRating() throws {
        let query = HomeViewModel.heroQuery(.topUnwatched)
        #expect(query.filters == ["IsUnplayed"])
        #expect(query.sortBy == "CommunityRating")
        #expect(query.sortOrder == "Descending")
        #expect(query.imageTypes == [.backdrop])

        let movie = try item(#"{"Id":"m","Name":"Movie","Type":"Movie","CommunityRating":8.0}"#)
        let higherRated = try item(#"{"Id":"h","Name":"Higher Rated","Type":"Movie","CommunityRating":9.5}"#)
        #expect(HomeViewModel.orderHeroCandidates([[movie], [higherRated]], mode: .topUnwatched).map(\.id) == ["h", "m"])
    }

    @Test func randomMovieDisplaysExactlyOneMovie() throws {
        let query = HomeViewModel.heroQuery(.randomMovie)
        #expect(query.includeItemTypes == [.movie])
        #expect(query.sortBy == "Random")
        #expect(query.imageTypes == [.backdrop])
        #expect(query.limit == 1)

        let first = try item(#"{"Id":"a","Name":"First","Type":"Movie"}"#)
        let second = try item(#"{"Id":"b","Name":"Second","Type":"Movie"}"#)
        let picks = HomeViewModel.orderHeroCandidates([[first], [second]], mode: .randomMovie)
        #expect(picks.count == 1)
        #expect(picks.allSatisfy { $0 == first || $0 == second })
    }

    @Test func recommendationsUseTheLibraryScopeAndSkipWatchedAndDuplicateMovies() throws {
        let query = HomeViewModel.heroQuery(.recommendations, mobile: true)
        let endpoint = JellyfinEndpoint.movieRecommendations(userID: "viewer", parentID: "films", limit: 16, fields: query.fields)
        #expect(endpoint.path == "/Movies/Recommendations")
        #expect(endpoint.queryItems?.first(where: { $0.name == "ParentId" })?.value == "films")
        #expect(query.fields.contains("LocalTrailerCount"))

        let watched = try item(#"{"Id":"seen","Name":"Seen","Type":"Movie","UserData":{"Played":true}}"#)
        let first = try item(#"{"Id":"a","Name":"First","Type":"Movie","ProviderIds":{"Tmdb":"42"}}"#)
        let duplicate = try item(#"{"Id":"copy","Name":"Copy","Type":"Movie","ProviderIds":{"Tmdb":"42"}}"#)
        let second = try item(#"{"Id":"b","Name":"Second","Type":"Movie"}"#)
        let picks = HomeViewModel.orderHeroCandidates([[first, watched], [duplicate, second]], mode: .recommendations)
        #expect(picks.map(\.id) == ["a", "b"])
    }

    private func item(_ json: String) throws -> JellyfinItem {
        try JSONDecoder().decode(JellyfinItem.self, from: Data(json.utf8))
    }
}
