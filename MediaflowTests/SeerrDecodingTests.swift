import Testing
import Foundation
import SwiftUI
@testable import Mediaflow

@MainActor
struct SeerrDecodingTests {
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try decoder.decode(type, from: Data(json.utf8))
    }

    /// 7 is the server's DELETED and must survive the decode; 6 (blocklisted) has no UI and stays unknown.
    @Test func mediaStatusMapsKnownAndFallsBackUnknown() throws {
        let values = try decode([SeerrMediaStatus].self, "[5, 2, 6, 7, 1000]")
        #expect(values == [.available, .pending, .unknown, .deleted, .unknown])
    }

    @Test func mediaStatusOneBadElementDoesNotAbortArray() throws {
        let values = try decode([SeerrMediaStatus].self, "[2, 99]")
        #expect(values == [.pending, .unknown])
    }

    @Test func requestStatusFallsBackToPendingApproval() throws {
        let values = try decode([SeerrRequestStatus].self, "[5, 99]")
        #expect(values == [.completed, .pendingApproval])
    }

    @Test func mediaTypeFallsBackToUnknown() throws {
        let values = try decode([SeerrMediaType].self, "[\"movie\", \"tv\", \"person\", \"wibble\"]")
        #expect(values == [.movie, .tv, .person, .unknown])
    }

    @Test func movieReleaseDatesChooseTheCountryForEachFormat() throws {
        let movie = try decode(SeerrMovieDetail.self, """
            {
                "id": 123, "title": "Sample", "releaseDate": "2026-10-01",
                "releases": {"results": [
                    {"iso_3166_1": "FR", "release_dates": [
                        {"type": 3, "release_date": "2026-10-07T00:00:00.000Z"},
                        {"type": 5, "release_date": "2027-01-21T00:00:00.000Z"}
                    ]},
                    {"iso_3166_1": "US", "release_dates": [
                        {"type": 3, "release_date": "2026-10-09T00:00:00.000Z"},
                        {"type": 4, "release_date": ""},
                        {"type": 4, "release_date": "2026-11-17T00:00:00.000Z"},
                        {"type": 5, "release_date": "2027-01-19T00:00:00.000Z"}
                    ]}
                ]}
            }
            """)
        let rows = TechFacts.MovieReleases(releases: movie.releases, region: "FR",
                                           fallbackPremiere: ReleaseDay(movie.releaseDate)).rows
        let theatrical = try #require(TechFacts.premiereText("2026-10-07"))
        let digital = try #require(TechFacts.premiereText("2026-11-17"))
        let physical = try #require(TechFacts.premiereText("2027-01-21"))
        let unitedStates = Locale.current.localizedString(forRegionCode: "US") ?? "US"

        #expect(rows == [
            .init(id: "premiere", label: .key("catalog.title.theatricalRelease"), value: theatrical),
            .init(id: "digital", label: .key("catalog.title.digitalRelease"), value: "\(digital) · \(unitedStates)"),
            .init(id: "physical", label: .key("catalog.title.physicalRelease"), value: physical)
        ])
    }

    @Test func movieReleaseDatesOmitMissingFormatsAndDuplicatePremiere() throws {
        let premiere = try #require(ReleaseDay("2026-11-17"))
        let movie = try decode(SeerrMovieDetail.self, """
            {
                "id": 123, "title": "Sample", "releaseDate": "2026-11-17",
                "releases": {"results": [{"iso_3166_1": "US", "release_dates": [
                    {"type": 4, "release_date": "2026-11-17T00:00:00.000Z"},
                    {"type": 6, "release_date": "2026-12-01T00:00:00.000Z"}
                ]}]}
            }
            """)

        #expect(TechFacts.MovieReleases(releases: movie.releases, region: "US", fallbackPremiere: premiere).rows.map(\.id)
                == ["digital"])
        #expect(TechFacts.MovieReleases(releases: nil, region: "US", fallbackPremiere: premiere).rows
                == [.init(id: "premiere", label: .key("detail.tech.premiere"), value: premiere.formatted)])
    }
}

@MainActor
struct SeerrUpcomingDiscoverTests {
    private final class HTTPStub: HTTPClientProtocol, @unchecked Sendable {
        var responses: [(status: Int, body: String)]
        private(set) var endpoints: [APIEndpoint] = []

        init(_ responses: [(Int, String)]) { self.responses = responses }

        func requestData(
            baseURL: URL, endpoint: APIEndpoint, headers: [String: String]
        ) async throws -> (Data, HTTPURLResponse) {
            endpoints.append(endpoint)
            guard !responses.isEmpty else { throw APIError.invalidResponse }
            let reply = responses.removeFirst()
            if reply.status == 401 { throw APIError.unauthorized(message: nil) }
            let data = Data(reply.body.utf8)
            guard reply.status == 200 else { throw APIError.httpError(statusCode: reply.status, data: data) }
            let response = HTTPURLResponse(url: baseURL, statusCode: reply.status, httpVersion: nil, headerFields: nil)!
            return (data, response)
        }

        func request<T: Decodable>(
            baseURL: URL, endpoint: APIEndpoint, headers: [String: String], responseType: T.Type
        ) async throws -> T {
            let (data, _) = try await requestData(baseURL: baseURL, endpoint: endpoint, headers: headers)
            return try JSONDecoder().decode(T.self, from: data)
        }

        func request(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws {
            _ = try await requestData(baseURL: baseURL, endpoint: endpoint, headers: headers)
        }
    }

    private func service(using http: HTTPStub) -> SeerrDiscoverService {
        let client = SeerrClient(httpClient: http)
        client.baseURL = URL(string: "https://seerr.example")
        return SeerrDiscoverService(client: client)
    }

    @Test(arguments: [CatalogBrowseSection.upcomingMovies, .upcomingTV])
    func unavailableUpcomingRoutesUseTheDatedCatalog(_ section: CatalogBrowseSection) async throws {
        let isMovie = section == .upcomingMovies
        let type = isMovie ? "movie" : "tv"
        let category = isMovie ? "movies" : "tv"
        let dateKey = isMovie ? "primaryReleaseDateGte" : "firstAirDateGte"
        let http = HTTPStub([(isMovie ? 404 : 500, "{}"), (200, """
            {"page":2,"totalPages":3,"totalResults":23,"results":[
              {"id":9,"mediaType":"\(type)","title":"Premiere","posterPath":"/poster.jpg"}
            ]}
            """)])
        let page = try await service(using: http).browse(section, page: 2)

        #expect(http.endpoints.map(\.path) == ["/api/v1/discover/\(category)/upcoming", "/api/v1/discover/\(category)"])
        let query = try #require(http.endpoints.last?.queryItems)
        #expect(query.first(where: { $0.name == "page" })?.value == "2")
        let today = Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        #expect(query.first(where: { $0.name == dateKey })?.value == today)
        #expect(page.page == 2 && page.totalPages == 3)
        #expect(page.results.first?.displayTitle == "Premiere")
        #expect(page.results.first?.posterPath == "/poster.jpg")
    }

    @Test func anEmptyFirstPageCanRecoverAndARealEmptyPageStaysEmpty() async throws {
        let empty = #"{"page":1,"totalPages":0,"totalResults":0,"results":[]}"#
        let movie = #"{"page":1,"totalPages":1,"totalResults":1,"results":[{"id":9,"media_type":"movie","title":"A film","poster_path":"/poster.jpg"}]}"#
        let recovery = HTTPStub([(200, empty), (200, movie)])
        let unavailable = HTTPStub([(200, empty), (404, "{}")])

        #expect(try await service(using: recovery).browse(.upcomingMovies, page: 1).results.first?.posterPath == "/poster.jpg")
        #expect(try await service(using: unavailable).browse(.upcomingMovies, page: 1).results.isEmpty)
        #expect(recovery.endpoints.count == 2 && unavailable.endpoints.count == 2)
    }

    @Test(arguments: [CatalogBrowseSection.upcomingMovies, .upcomingTV])
    func firstPageRetriesAfterBothSeerrRoutesTemporarilyFail(_ section: CatalogBrowseSection) async throws {
        let isMovie = section == .upcomingMovies
        let kind = isMovie ? "movie" : "tv"
        let category = isMovie ? "movies" : "tv"
        let prefix = "/api/v1/discover/\(category)"
        let reply = """
            {"page":1,"totalPages":1,"totalResults":1,"results":[
              {"id":42,"mediaType":"\(kind)","title":"Premiere","posterPath":"/poster.jpg"}
            ]}
            """
        let http = HTTPStub([(503, "{}"), (503, "{}"), (200, reply)])
        let page = try await service(using: http).browse(section, page: 1)

        #expect(page.results.first?.posterPath == "/poster.jpg")
        #expect(http.endpoints.map(\.path) == [prefix + "/upcoming", prefix, prefix + "/upcoming"])
        let freshRequests = http.endpoints.allSatisfy(\.bypassesResponseCache)
        #expect(freshRequests)
    }

    @Test func emptyPrimaryDoesNotHideAnExpiredSeerrSession() async throws {
        let empty = #"{"page":1,"totalPages":0,"totalResults":0,"results":[]}"#
        let http = HTTPStub([(200, empty), (401, "{}")])
        do {
            _ = try await service(using: http).browse(.upcomingTV, page: 1)
            Issue.record("Expected rejection to propagate")
        } catch let error as APIError {
            #expect(error.isUnauthorized)
        }
        #expect(http.endpoints.count == 2)
    }

    @Test func explicitLanguageAndAuthorizationStayOnTheOriginalRoute() async throws {
        let movie = #"{"page":1,"totalPages":1,"totalResults":1,"results":[{"id":9,"mediaType":"movie"}]}"#
        let success = HTTPStub([(200, movie)])
        #expect(try await service(using: success).upcomingMovies(page: 1, language: "ru").results.count == 1)
        #expect(success.endpoints.count == 1)
        #expect(success.endpoints.first?.queryItems?.first(where: { $0.name == "language" })?.value == "ru")

        let denied = HTTPStub([(401, "{}")])
        do {
            _ = try await service(using: denied).browse(.upcomingTV, page: 1)
            Issue.record("Expected rejection to propagate")
        } catch let error as APIError {
            #expect(error.isUnauthorized)
        }
        #expect(denied.endpoints.map(\.path) == ["/api/v1/discover/tv/upcoming"])
    }
}

@MainActor
struct CatalogBrowseTests {
    @Test func sortedPagesKeepTheSectionConstraints() throws {
        let genre = CatalogFilter.tvGenre(id: 18, name: "Drama")
        let source = try #require(genre.sortableSources.first)
        let premiere = LibrarySort(key: .releaseDate, descending: false)
        let episodeOrder = SeerrEndpoint.discoverSorted(source: source, sort: premiere, page: 2)

        #expect(episodeOrder.path == "/api/v1/discover/tv")
        #expect(episodeOrder.queryItems == [
            URLQueryItem(name: "page", value: "2"),
            URLQueryItem(name: "sortBy", value: "first_air_date.asc"),
            URLQueryItem(name: "genre", value: "18")
        ])

        let upcoming = try #require(CatalogFilter.browse(.upcomingMovies).sortableSources.first)
        let queries = upcoming.queryItems(page: 1, sort: premiere)
        #expect(queries.first(where: { $0.name == "primaryReleaseDateGte" })?.value == SeerrCatalogSource.premiereFloor)
        #expect(CatalogFilter.browse(.trending).sortableSources.isEmpty)
    }

    @Test func titleSearchCombinesWithMediaTypeAndLibraryAvailability() throws {
        let items = try JSONDecoder().decode([SeerrMedia].self, from: Data("""
            [{"id":1,"mediaType":"movie","title":"Другой фильм","originalTitle":"Café"},
             {"id":1,"mediaType":"tv","name":"Кафе","originalName":"Café","mediaInfo":{"status":4}},
             {"id":2,"mediaType":"tv","name":"Другой сериал","originalName":"Café"}]
            """.utf8))
        var options = CatalogBrowseOptions(mediaType: .tv, availability: .inLibrary)
        #expect(items.filter { options.includes($0, matching: "cafe") }.map(\.stableKey) == ["tv-1"])
        options.availability = .outsideLibrary
        #expect(items.filter { options.includes($0, matching: "cafe") }.map(\.stableKey) == ["tv-2"])
        #expect(items.filter { options.includes($0, matching: "другой") }.map(\.stableKey) == ["tv-2"])
    }

    @Test func localSortKeepsMissingPremieresAfterDatedItemsInEitherDirection() throws {
        let items = try JSONDecoder().decode([SeerrMedia].self, from: Data("""
            [{"id":1,"mediaType":"movie","title":"Unknown"},
             {"id":2,"mediaType":"tv","name":"Earlier","firstAirDate":"2026-03-01"},
             {"id":3,"mediaType":"movie","title":"Later","releaseDate":"2026-10-09"}]
            """.utf8))
        var options = CatalogBrowseOptions(sort: LibrarySort(key: .releaseDate, descending: true))
        #expect(options.ordered(items).map(\.id) == [3, 2, 1])
        options.sort = LibrarySort(key: .releaseDate, descending: false)
        #expect(options.ordered(items).map(\.id) == [2, 3, 1])
    }
}
