import Testing
import Foundation
@testable import Mediaflow

/// `/api/v1/search` returns movies, series, people and collections in one `results` array, so the
/// response type has to sort them apart and survive an entry it cannot use (upstream #56).
@MainActor
struct SeerrSearchResultsTests {
    private let decoder: JSONDecoder = {
        // Mirrors SeerrClient; without it profilePath / knownFor would decode from the wrong keys.
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    private func decode(_ json: String) throws -> SeerrSearchResults {
        try decoder.decode(SeerrSearchResults.self, from: Data(json.utf8))
    }

    private func envelope(_ results: String) -> String {
        """
        {"page": 1, "totalPages": 3, "totalResults": 42, "results": \(results)}
        """
    }

    @Test func mixedResultsSplitByMediaType() throws {
        let response = try decode(envelope("""
        [
          {"id": 1, "mediaType": "movie", "title": "Late Night"},
          {"id": 2, "mediaType": "person", "name": "Mindy Kaling"},
          {"id": 3, "mediaType": "tv", "name": "The Office"}
        ]
        """))

        #expect(response.media.map(\.id) == [1, 3])
        #expect(response.media.map(\.mediaType) == [.movie, .tv])
        #expect(response.people.map(\.name) == ["Mindy Kaling"])
    }

    @Test func pagingMetadataSurvives() throws {
        let response = try decode(envelope("[]"))

        #expect(response.page == 1)
        #expect(response.totalPages == 3)
        #expect(response.totalResults == 42)
    }

    @Test func personKeepsProfilePath() throws {
        let response = try decode(envelope("""
        [{"id": 2, "mediaType": "person", "name": "Mindy Kaling", "profilePath": "/abc.jpg"}]
        """))

        #expect(response.people.first?.profilePath == "/abc.jpg")
    }

    @Test func knownForSummaryJoinsTheFirstTwoTitles() throws {
        let response = try decode(envelope("""
        [{"id": 2, "mediaType": "person", "name": "Mindy Kaling", "knownFor": [
          {"id": 10, "mediaType": "tv", "name": "The Office"},
          {"id": 11, "mediaType": "movie", "title": "Ocean's Eight"},
          {"id": 12, "mediaType": "movie", "title": "Inside Out"}
        ]}]
        """))

        #expect(response.people.first?.knownForSummary == "The Office, Ocean's Eight")
    }

    @Test func personWithoutCreditsHasNoSummary() throws {
        let response = try decode(envelope("""
        [{"id": 2, "mediaType": "person", "name": "Mindy Kaling"}]
        """))

        #expect(response.people.first?.knownForSummary == nil)
    }

    /// A credit with neither title nor name would otherwise contribute an empty segment ", ".
    @Test func untitledCreditsAreSkippedInTheSummary() throws {
        let response = try decode(envelope("""
        [{"id": 2, "mediaType": "person", "name": "Mindy Kaling", "knownFor": [
          {"id": 10, "mediaType": "movie"},
          {"id": 11, "mediaType": "movie", "title": "Ocean's Eight"}
        ]}]
        """))

        #expect(response.people.first?.knownForSummary == "Ocean's Eight")
    }

    /// Collections are searchable in Jellyseerr but have no Mediaflow destination, so they drop out
    /// of both lists rather than landing in the catalog row as an unopenable card.
    @Test func collectionEntriesAreDropped() throws {
        let response = try decode(envelope("""
        [
          {"id": 4, "mediaType": "collection", "name": "The Godfather Collection"},
          {"id": 1, "mediaType": "movie", "title": "Late Night"}
        ]
        """))

        #expect(response.media.map(\.id) == [1])
        #expect(response.people.isEmpty)
    }

    /// The whole search must not fail because one entry is malformed; the person here has no name.
    @Test func malformedEntryDoesNotAbortTheSearch() throws {
        let response = try decode(envelope("""
        [
          {"id": 2, "mediaType": "person"},
          {"id": 3, "mediaType": "person", "name": "Mindy Kaling"},
          {"id": 1, "mediaType": "movie", "title": "Late Night"}
        ]
        """))

        #expect(response.people.map(\.name) == ["Mindy Kaling"])
        #expect(response.media.map(\.id) == [1])
    }

    /// Credits are decoration under the name; a broken one costs the summary, not the person.
    @Test func malformedCreditDoesNotDropThePerson() throws {
        let response = try decode(envelope("""
        [{"id": 2, "mediaType": "person", "name": "Mindy Kaling", "knownFor": [
          {"mediaType": "movie", "title": "Missing Its Id"}
        ]}]
        """))

        #expect(response.people.map(\.name) == ["Mindy Kaling"])
        #expect(response.people.first?.knownForSummary == nil)
    }

    @Test func missingResultsKeyDecodesToEmptyLists() throws {
        let response = try decoder.decode(
            SeerrSearchResults.self,
            from: Data(#"{"page": 1, "totalPages": 1, "totalResults": 0}"#.utf8)
        )

        #expect(response.media.isEmpty)
        #expect(response.people.isEmpty)
    }
}

@MainActor
struct MobileSearchPremiereTests {
    private func movie(_ id: Int, title: String = "Премьера", date: String = "2099-12-10") -> SeerrMedia {
        SeerrMedia(id: id, mediaType: .movie, title: title, name: nil, originalTitle: nil,
                   originalName: nil, overview: nil, posterPath: nil, backdropPath: nil,
                   releaseDate: date, firstAirDate: nil, voteAverage: nil, mediaInfo: nil)
    }

    private func page(_ number: Int, _ results: [SeerrMedia], total: Int = 100) -> SeerrDiscoverResult {
        SeerrDiscoverResult(page: number, totalPages: total, totalResults: total * 20, results: results)
    }

    private func movieIDs(_ releases: [MobileSearchPremiere]) -> [Int] {
        releases.map {
            guard case .movie(let media) = $0.source else {
                Issue.record("Expected only movie releases")
                return -1
            }
            return media.id
        }
    }

    @Test func releaseFeedKeepsBothTitlesAndRoutesToTheSeries() async throws {
        let series = JellyfinItem(seriesStub: "series", name: "Маяк").stamped(serverID: "host")
        let episode = JellyfinItem(upcomingEpisodeOf: series, seasonNumber: 2, episodeNumber: 7,
                                   name: "Зимний рейс", airDate: "2099-12-10T00:00:00Z")
        let feed = MobileSearchPremiere.Feed()
        await feed.load(.preview, whileCurrent: { true }) { number in page(number, [movie(1), movie(2)]) }
        feed.setEpisodes([episode, episode])
        #expect(feed.visibleItems.count == 3 && feed.preview.count == 2)
        let release = try #require(feed.preview.last)
        #expect(release.day == "2099-12-10")
        #expect(release.title == "Маяк")
        #expect(release.episodeDetail(policy: .disabled) == "S2, E7 · Зимний рейс")
        guard case .episode(_, let target) = release.source else { Issue.record("Expected episode"); return }
        #expect(target.type == .series && target.id == series.id && target.serverID == "host")
        let hidden = SpoilerPolicy(hideEpisodes: true, hideMovies: false, userID: "profile",
                                   revealedKeys: [], hideEpisodeTitles: true)
        #expect(release.episodeDetail(policy: hidden) == "S2, E7")
        #expect(feed.preview.first?.episodeDetail(policy: .disabled) == nil)
        await feed.load(.section, whileCurrent: { true }) { number in page(number, [movie(3)], total: 2) }
        #expect(feed.visibleItems.count == 4 && feed.visibleItems[1].id == release.id)
    }

    @Test func releasesDoNotRepeatShowNamesOrUseUnknownAndPastDates() throws {
        let series = JellyfinItem(seriesStub: "series", name: "Маяк")
        func episode(_ number: Int, _ date: String) -> JellyfinItem {
            JellyfinItem(upcomingEpisodeOf: series, seasonNumber: 2, episodeNumber: number, name: "Маяк", airDate: date)
        }
        let feed = MobileSearchPremiere.Feed()
        feed.setEpisodes([episode(4, "2099-12-31"), episode(1, "2000-01-01"),
                          episode(2, "2099-02-29"), episode(3, "2099-11-30")])
        #expect(feed.visibleItems.map(\.day) == ["2099-11-30", "2099-12-31"])
        #expect(feed.visibleItems.first?.episodeDetail(policy: .disabled) == "S2, E3")
        #expect(feed.showsShelf)
    }

    @Test func previewStopsAfterOnePageAndSectionPreservesItsRemainingMovies() async {
        let feed = MobileSearchPremiere.Feed()
        var requests: [Int] = []
        await feed.load(.preview, whileCurrent: { true }) { number in
            requests.append(number)
            return page(number, [movie(1), movie(2), movie(3)])
        }
        #expect(requests == [1])
        #expect(movieIDs(feed.preview) == [1, 2])

        await feed.load(.section, whileCurrent: { true }) { number in
            requests.append(number)
            return page(number, (3...35).map { movie($0) })
        }
        #expect(requests == [1, 2])
        #expect(movieIDs(feed.items) == Array(1...30))
        #expect(feed.nextPage == nil)
    }

    @Test func sparseCatalogKeepsAnEntryPointAndBoundsEachLoad() async {
        let feed = MobileSearchPremiere.Feed()
        var requests: [Int] = []
        let rejected = [movie(1, title: "Not translated"), movie(2, date: "2000-01-01"),
                        movie(3, date: "invalid"), SeerrMedia.stub(tmdbID: 4, mediaType: .tv)]
        await feed.load(.preview, whileCurrent: { true }) { number in
            requests.append(number)
            return page(number, rejected)
        }
        #expect(requests == [1, 2])
        #expect(feed.items.isEmpty)
        #expect(feed.showsShelf)

        await feed.load(.section, whileCurrent: { true }) { number in
            requests.append(number)
            return page(number, [movie(5)])
        }
        #expect(requests == Array(1...7))
        #expect(movieIDs(feed.items) == [5])
        #expect(feed.nextPage == 8)
        await feed.load(.section, whileCurrent: { true }) { number in
            requests.append(number)
            return page(number, [movie(6)], total: 8)
        }
        #expect(requests == Array(1...8))
        #expect(movieIDs(feed.items) == [5, 6])
        #expect(feed.nextPage == nil)
    }

    @Test func cancelledResponseDoesNotReplaceOrAdvanceThePreview() async {
        let feed = MobileSearchPremiere.Feed()
        await feed.load(.preview, whileCurrent: { true }) { number in page(number, [movie(1), movie(2)]) }
        let task = Task { @MainActor in
            await feed.load(.section, whileCurrent: { true }) { number in
                // Simulate a server response delivered after the navigation task was cancelled.
                withUnsafeCurrentTask { $0?.cancel() }
                return page(number, [movie(3)], total: 2)
            }
        }
        await task.value
        #expect(movieIDs(feed.items) == [1, 2])
        #expect(feed.nextPage == 2)
        #expect(!feed.isLoading)

        var current = true
        await feed.load(.section, whileCurrent: { current }) { number in
            current = false
            return page(number, [movie(4)], total: 2)
        }
        #expect(movieIDs(feed.items) == [1, 2])
        #expect(feed.nextPage == 2)
        await feed.load(.section, whileCurrent: { true }) { number in page(number, [movie(5)], total: 2) }
        #expect(movieIDs(feed.items) == [1, 2, 5])
        #expect(feed.nextPage == nil)
    }
}
