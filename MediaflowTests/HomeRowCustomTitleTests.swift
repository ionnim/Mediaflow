import Testing
import Foundation
@testable import Mediaflow

/// A row's own heading (Customize Home) has to survive everything that rewrites the stored rows:
/// the lossy load, the library reconcile and the cloud payload, which is the stored JSON verbatim.
@MainActor
struct HomeRowCustomTitleTests {
    private static func scope() -> String { "test-customTitle-\(UUID().uuidString)" }

    @Test func titleSurvivesSaveAndLossyLoad() {
        let scope = Self.scope()
        var configs = HomeRowConfig.defaultConfig()
        let index = configs.firstIndex { $0.type == .latestMovies }!
        configs[index].customTitle = "Trending Movies"
        HomeRowConfig.saveToStorage(configs, scope: scope)

        let loaded = HomeRowConfig.loadFromStorage(scope: scope)
        #expect(loaded.first { $0.type == .latestMovies }?.customTitle == "Trending Movies")
        #expect(loaded.filter { $0.customTitle != nil }.count == 1)
    }

    @Test func storedConfigWithoutTheFieldLoadsWithoutTitle() throws {
        let scope = Self.scope()
        let legacy = #"[{"type":"latestMovies","isEnabled":true,"sortOrder":0}]"#
        HomeRowConfig.setRawConfigData(Data(legacy.utf8), scope: scope)
        let loaded = HomeRowConfig.loadFromStorage(scope: scope)
        #expect(loaded.first { $0.type == .latestMovies }?.customTitle == nil)
    }

    @Test func reconcileKeepsTitleOfPerLibraryRow() {
        let libraries = [
            JellyfinLibrary(id: "a", name: "Movies", collectionType: "movies", imageTags: nil),
            JellyfinLibrary(id: "b", name: "Trending Movies", collectionType: "movies", imageTags: nil),
        ]
        var configs = HomeRowConfig.reconciled(stored: HomeRowConfig.defaultConfig(), libraries: libraries)
        let index = configs.firstIndex { $0.libraryID == "b" }!
        configs[index].customTitle = "Trending"

        let again = HomeRowConfig.reconciled(stored: configs, libraries: libraries)
        #expect(again.first { $0.libraryID == "b" }?.customTitle == "Trending")
    }

    @Test func resetDropsTitles() {
        var configs = HomeRowConfig.defaultConfig()
        configs[0].customTitle = "Mine"
        #expect(HomeRowConfig.resetToDefault(current: configs).allSatisfy { $0.customTitle == nil })
    }

    @Test func sanitizedTitleTrimsCapsAndClears() {
        #expect(HomeRowConfig.sanitizedTitle("  Trending  ") == "Trending")
        #expect(HomeRowConfig.sanitizedTitle("   ") == nil)
        #expect(HomeRowConfig.sanitizedTitle(String(repeating: "x", count: 200))?.count
            == HomeRowConfig.maxCustomTitleLength)
    }

    @Test func retiredRowsAreSkippedAndOtherRowsKeepTheirConfiguration() throws {
        let scope = Self.scope()
        defer { UserDefaults.standard.removeObject(forKey: "homeRowConfigs.\(scope)") }
        let legacy = """
        [
            {"type":"continueWatching","isEnabled":true,"sortOrder":2,"customTitle":"Keep watching"},
            {"type":"traktWatchlist","isEnabled":true,"sortOrder":3},
            {"type":"traktLists","isEnabled":true,"sortOrder":4},
            {"type":"latestMovies","isEnabled":false,"sortOrder":5,"customTitle":"Recent films"}
        ]
        """
        HomeRowConfig.setRawConfigData(Data(legacy.utf8), scope: scope)
        let rows = HomeRowConfig.loadFromStorage(scope: scope)

        #expect(rows.map(\.type).contains(.nextUp))
        #expect(rows.count == HomeRowConfig.defaultConfig().count)
        let resume = try #require(rows.first { $0.type == .continueWatching })
        let movies = try #require(rows.first { $0.type == .latestMovies })
        #expect(resume == HomeRowConfig(type: .continueWatching, isEnabled: true, sortOrder: 2, customTitle: "Keep watching"))
        #expect(movies == HomeRowConfig(type: .latestMovies, isEnabled: false, sortOrder: 5, customTitle: "Recent films"))
        #expect(rows.dropFirst(2).allSatisfy { $0.sortOrder > movies.sortOrder })
    }
}
