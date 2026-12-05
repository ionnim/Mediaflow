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
                                           fallbackPremiere: TechFacts.premiereText(movie.releaseDate)).rows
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
        let premiere = try #require(TechFacts.premiereText("2026-11-17"))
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
                == [.init(id: "premiere", label: .key("detail.tech.premiere"), value: premiere)])
    }
}
