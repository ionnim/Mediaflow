import CoreGraphics
import Foundation
import Testing
#if os(iOS) || os(tvOS)
import SwiftUI
import UIKit
#endif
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

    #if os(iOS) || os(tvOS)
    @MainActor @Test func searchRecognizesVisibleAndUpcomingRowsInAScrollView() async throws {
        // The viewport must come from the actual scroll view, including in a lazy grid.
        // A missing coordinate space would leave visible tiles without posters.
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        var lanes: [Int: AsyncSemaphore.Lane] = [:]
        let grid = ScrollView {
            LazyVGrid(columns: [GridItem(.flexible())], spacing: 0) {
                ForEach(0..<6) { index in
                    Color.clear.frame(height: 100)
                        .onGeometryChange(for: AsyncSemaphore.Lane?.self) { proxy in
                            SearchGenreArtworkLoader.lane(size: proxy.size, viewport: proxy.bounds(of: .scrollView))
                        } action: { lanes[index] = $0 }
                }
            }
        }
        .frame(width: 300, height: 250)
        let host = UIHostingController(rootView: grid)
        window.rootViewController = host
        window.isHidden = false
        host.view.layoutIfNeeded()
        let deadline = ContinuousClock.now + .seconds(2)
        while lanes[2] == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(lanes[0] == .interactive)
        #expect(lanes[2] == .interactive)
        // LazyVGrid may defer construction of the next row. If present it must be background work.
        if let next = lanes[3] { #expect(next == .background) }
        #expect(lanes[4] == nil)
    }

    @Test func searchPreparesOnlyOneRowBeyondTheViewport() {
        let tile = CGSize(width: 175, height: 100)
        func lane(bottom: CGFloat) -> AsyncSemaphore.Lane? {
            SearchGenreArtworkLoader.lane(size: tile, viewport: CGRect(x: -10, y: bottom - 500, width: 400, height: 500))
        }
        #expect(lane(bottom: -101) == nil)
        #expect(lane(bottom: -75) == .background)
        #expect(lane(bottom: 1) == .interactive)
        #expect(lane(bottom: 601) == nil)
        #expect(SearchGenreArtworkLoader.lane(size: tile, viewport: nil) == nil)
    }

    @MainActor @Test func searchWarmupKeepsTheRankedPairAndSavesTheVisibleLookup() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FilterCache(directory: directory)
        let identity = CacheIdentity(serverID: "server", userID: "profile")
        let action = tag("Action")
        let candidates = try [
            item("anime", genres: ["Action"], tags: ["anime"], primary: "animated"),
            item("first", genres: ["Action"], primary: "poster", backdrop: "fallback"),
            item("noise", genres: ["Crime"], primary: "other"),
            item("second", genres: ["Action"], type: "Series", primary: "series")
        ]
        var calls = 0
        for _ in 0..<2 {
            let result = try await SearchGenreArtworkLoader.resolve(for: action, identity: identity, cache: cache,
                                                                  whileCurrent: { true }) { query in
                calls += 1
                #expect(query.imageTypes == [.primary])
                #expect(query.genreIDs == ["Action"])
                #expect(query.limit == 24)
                #expect(query.sortBy == "CommunityRating,SortName")
                #expect(query.sortOrder == "Descending")
                #expect(query.fields == "Tags,Genres")
                #expect(query.enableUserData == false)
                #expect(query.enableTotalRecordCount == false)
                return candidates
            }
            #expect(result.posters == GenreTilePick.searchArtwork(for: action, primaryItems: candidates))
            #expect(result.posters.map(\.itemID) == ["first", "second"])
        }
        #expect(calls == 1)
    }

    @MainActor @Test(arguments: [false, true])
    func searchWarmupChecksTheProfileDuringBackdropFallback(switchProfile: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FilterCache(directory: directory)
        let identity = CacheIdentity(serverID: "server", userID: "profile")
        let western = tag("Western")
        let first = try item("first", genres: ["Western"], primary: "poster")
        let second = try item("second", genres: ["Western"], backdrop: "backdrop")
        var current = true
        var calls: [ImageType] = []
        do {
            let result = try await SearchGenreArtworkLoader.resolve(for: western, identity: identity, cache: cache,
                                                                  whileCurrent: { current }) { query in
                calls += query.imageTypes ?? []
                if query.imageTypes == [.primary] { return [first] }
                current = !switchProfile
                return [second]
            }
            #expect(!switchProfile)
            #expect(result.posters.map(\.itemID) == ["first", "second"])
        } catch is CancellationError {
            #expect(switchProfile)
        }
        #expect(calls == [.primary, .backdrop])
        #expect((cache.searchGenreArtwork(for: western, identity: identity) == nil) == switchProfile)
    }
    #endif
}
