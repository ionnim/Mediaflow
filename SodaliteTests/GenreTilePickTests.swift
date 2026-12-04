import Foundation
import Testing
@testable import Mediaflow

@Suite("GenreTilePick")
struct GenreTilePickTests {
    private func tag(_ name: String) -> JellyfinGenre {
        JellyfinGenre(name: name, sources: [NamedItem(id: name, name: name)])
    }

    private func item(_ id: String, genres: [String]?, type: String = "Movie", tags: [String] = [],
                      primary: String? = nil, backdrop: String? = nil) throws -> JellyfinItem {
        var json: [String: Any] = ["Id": id, "Name": id, "Type": type, "Tags": tags]
        if let genres { json["Genres"] = genres }
        if let primary { json["ImageTags"] = ["Primary": primary] }
        if let backdrop { json["BackdropImageTags"] = [backdrop] }
        return try JSONDecoder().decode(JellyfinItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func fieldsAddGenresOnce() {
        #expect(GenreTilePick.fields("") == "Genres")
        #expect(GenreTilePick.fields("ImageTags") == "ImageTags,Genres")
        #expect(GenreTilePick.fields("ImageTags,genres") == "ImageTags,genres")
    }

    /// The reported server: every probe answers with the same unfiltered item.
    @Test func ignoredFilterLeavesTilesWithoutArtwork() throws {
        let tags = [tag("Action"), tag("Comedy")]
        let same = try item("x", genres: ["Romance"])
        let picks = GenreTilePick.pick(tags: tags, candidates: ["action": [same], "comedy": [same]])
        #expect(picks.count == 2)
        #expect(picks["action"]! == nil)
        #expect(picks["comedy"]! == nil)
    }

    @Test func emptyProbeDropsTheTile() throws {
        let tags = [tag("Action"), tag("Western")]
        let picks = GenreTilePick.pick(tags: tags, candidates: ["action": [try item("a", genres: ["Action"])], "western": []])
        #expect(picks["action"]??.id == "a")
        #expect(picks["western"] == nil)
    }

    @Test func laterTilePrefersAnUnusedItem() throws {
        let tags = [tag("Action"), tag("Crime")]
        let both = try item("both", genres: ["Action", "Crime"])
        let crime = try item("crime", genres: ["crime"])
        let picks = GenreTilePick.pick(tags: tags, candidates: ["action": [both], "crime": [both, crime]])
        #expect(picks["action"]??.id == "both")
        #expect(picks["crime"]??.id == "crime")
    }

    @Test func repeatsOnlyWhenNothingElseMatches() throws {
        let tags = [tag("Action"), tag("Crime")]
        let both = try item("both", genres: ["Action", "Crime"])
        let picks = GenreTilePick.pick(tags: tags, candidates: ["action": [both], "crime": [both, try item("n", genres: nil)]])
        #expect(picks["crime"]??.id == "both")
    }

    @Test func searchActionPrefersLiveActionAndChecksBothGenreNames() throws {
        let action = JellyfinGenre(name: "Боевик", sources: [NamedItem(id: "a", name: "Action"),
                                                             NamedItem(id: "b", name: "боевик")])
        let avatar = try item("avatar", genres: ["Action", "Анимация"], type: "Series", primary: "a")
        let crime = try item("crime", genres: ["Crime"], primary: "b")
        let anime = try item("anime", genres: ["Action"], tags: ["anime"], primary: "c")
        let series = try item("live-series", genres: ["Боевик"], type: "Series", primary: "d")
        let movie = try item("live-film", genres: ["Action"], primary: "e")
        let choices = GenreTilePick.searchArtwork(for: action, primaryItems: [avatar, crime, anime, series, series, movie])
        #expect(choices.map(\.itemID) == ["live-series", "live-film"])
        #expect(GenreTilePick.searchArtwork(for: action, primaryItems: [avatar, anime, movie])
            .map(\.itemID) == ["live-film"])
        #expect(GenreTilePick.searchArtwork(for: action, primaryItems: [avatar]).map(\.itemID) == ["avatar"])
    }

    @Test func searchAnimeCanUseTaggedSeriesAndBackdropArtwork() throws {
        let tagged = try item("tagged", genres: ["Animation"], type: "Series", tags: ["аниме"], backdrop: "d")
        let cartoon = try item("cartoon", genres: ["Animation"], type: "Series", backdrop: "c")
        let anime = JellyfinGenre.anime(russian: true)
        #expect(GenreTilePick.searchArtwork(for: anime, primaryItems: [cartoon, tagged]).isEmpty)
        #expect(GenreTilePick.searchArtwork(for: anime, primaryItems: [], backdropItems: [cartoon, tagged])
            == [.init(itemID: "tagged", imageType: .backdrop, tag: "d")])
    }

    @Test func searchUsesADifferentTitlesBackdropForTheSecondCover() throws {
        let western = JellyfinGenre(name: "Вестерн", sources: [NamedItem(id: "", name: "вестерн")])
        let first = try item("first", genres: ["вестерн"], primary: "p1", backdrop: "b1")
        let second = try item("second", genres: ["Вестерн"], backdrop: "b2")
        let unrelated = try item("other", genres: ["Drama"], backdrop: "other")
        let collage = GenreTilePick.searchArtwork(for: western, primaryItems: [first], backdropItems: [first, unrelated, second])
        #expect(collage == [.init(itemID: "first", imageType: .primary, tag: "p1", fallbackBackdropTag: "b1"),
                            .init(itemID: "second", imageType: .backdrop, tag: "b2")])
        #expect(GenreTilePick.searchArtwork(for: western, primaryItems: [first], backdropItems: [first]).count == 1)
    }

    @Test func searchCanFillASecondCoverFromAnAnimatedGenreMatch() throws {
        let martialArts = JellyfinGenre(name: "Боевые искусства", sources: [])
        let cartoon = try item("cartoon", genres: ["Animation"], tags: ["martial arts"], primary: "a")
        let film = try item("film", genres: ["Action"], tags: ["martial arts"], primary: "p")
        let collage = GenreTilePick.searchArtwork(for: martialArts, primaryItems: [cartoon, film])
        #expect(collage.map(\.itemID) == ["film", "cartoon"])
    }
}
