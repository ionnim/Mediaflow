import Foundation
import Testing
@testable import Mediaflow

/// Robius (Discord, 2026-10-08): a game show names its contestants in the episode title.
@Suite("Spoiler episode titles")
struct SpoilerEpisodeTitleTests {

    private func episode(index: Int? = 12, series: String? = "Jeopardy!", percentage: Double? = nil) throws -> JellyfinItem {
        var json = #"{"Id":"e1","Name":"Alice vs. Bob","Type":"Episode","SeriesId":"s1","ParentIndexNumber":3"#
        if let index { json += #","IndexNumber":\#(index)"# }
        if let series { json += #","SeriesName":"\#(series)""# }
        if let percentage { json += #","UserData":{"PlayedPercentage":\#(percentage)}"# }
        json += "}"
        return try JSONDecoder().decode(JellyfinItem.self, from: Data(json.utf8))
    }

    private func policy(titles: Bool = true) -> SpoilerPolicy {
        SpoilerPolicy(hideEpisodes: true, hideMovies: false, userID: "u1",
                      revealedKeys: [], hideEpisodeTitles: titles)
    }

    @Test("a veiled name stands in as its number, an unnumbered one as a bare word")
    func displayNameFallback() throws {
        #expect(policy().displayName(of: try episode()) != "Alice vs. Bob")
        #expect(policy().displayName(of: try episode()).contains("12"))
        #expect(!policy().displayName(of: try episode(index: nil)).isEmpty)
        #expect(policy(titles: false).displayName(of: try episode()) == "Alice vs. Bob")
    }

    @Test("the player keeps the series and the numbers and loses only the name")
    func playerTitleLines() throws {
        let lines = PlayerTitleLines(item: try episode(), spoilerPolicy: policy())
        #expect(lines.header == "Jeopardy!")
        #expect(lines.subtitle == "S3, E12")
        #expect(PlayerTitleLines(item: try episode()).subtitle == "S3, E12 · Alice vs. Bob")
    }

    @Test("without a series name the header falls back to the stand-in, not the name")
    func playerHeaderWithoutSeries() throws {
        let lines = PlayerTitleLines(item: try episode(series: nil), spoilerPolicy: policy())
        #expect(lines.header != "Alice vs. Bob")
    }
}
