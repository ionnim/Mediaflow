import Testing
import Foundation
#if os(tvOS)
import SwiftUI
#endif
@testable import Mediaflow

/// The library grids' sort choice (upstream #78): what it sends to Jellyfin, what it stores, and what
/// it does with a value it cannot read.
struct LibrarySortTests {

    @Test("the default is what every grid shipped with before the picker existed")
    func defaultMatchesShippedBehaviour() {
        #expect(LibrarySort.default.jellyfinSortBy == "SortName")
        #expect(LibrarySort.default.jellyfinSortOrder == "Ascending")
    }

    @Test("every key maps to a Jellyfin sort field")
    func keysMapToJellyfin() {
        let expected: [LibrarySortKey: String] = [
            .title: "SortName",
            .releaseDate: "PremiereDate",
            .dateAdded: "DateCreated",
            .rating: "CommunityRating",
            .runtime: "Runtime"
        ]
        for key in LibrarySortKey.allCases {
            #expect(key.jellyfinValue == expected[key], "\(key.rawValue) lost its Jellyfin field")
        }
    }

    /// Ties would otherwise come back in an order that is not stable between requests, and the grid
    /// paginates: an unstable order duplicates items on one page and drops them from the next.
    @Test("non-title keys carry SortName as the tiebreaker")
    func tiebreaker() {
        for key in LibrarySortKey.allCases where key != .title {
            let sort = LibrarySort(key: key, descending: true)
            #expect(sort.jellyfinSortBy == "\(key.jellyfinValue),SortName")
        }
        #expect(LibrarySort(key: .title, descending: true).jellyfinSortBy == "SortName")
    }

    @Test("the sort replaces whatever the tile query was built with")
    func appliedOverridesQuery() {
        let query = ItemQuery(sortBy: "SortName", sortOrder: "Ascending", fields: "")
        let applied = LibrarySort(key: .rating, descending: true).applied(to: query)
        #expect(applied.sortBy == "CommunityRating,SortName")
        #expect(applied.sortOrder == "Descending")
    }

    @Test("storage survives a round trip")
    func storageRoundTrip() {
        for key in LibrarySortKey.allCases {
            for descending in [true, false] {
                let sort = LibrarySort(key: key, descending: descending)
                #expect(LibrarySort(storedValue: sort.storageValue) == sort)
            }
        }
    }

    @Test("Library releases exclude unaired entries without widening the caller's date window")
    func libraryReleaseWindow() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let newest = LibrarySort(key: .releaseDate, descending: true)
        var movies = ItemQuery(includeItemTypes: [.movie], fields: "")
        #expect(newest.applied(to: movies, libraryDate: date).maxPremiereDate == date)
        #expect(newest.applied(to: movies).maxPremiereDate == nil)
        #expect(newest.toggled(to: .releaseDate).applied(to: movies, libraryDate: date).maxPremiereDate == nil)
        #expect(LibrarySort.default.applied(to: movies, libraryDate: date).maxPremiereDate == nil)
        movies.maxPremiereDate = date.addingTimeInterval(-3600)
        #expect(newest.applied(to: movies, libraryDate: date).maxPremiereDate == movies.maxPremiereDate)
        let sets = ItemQuery(includeItemTypes: [.boxSet], fields: "")
        #expect(newest.applied(to: sets, libraryDate: date).maxPremiereDate == nil)
    }

    /// A missing value is a fresh install, an unreadable one a key written by a newer build. Neither
    /// may fail the read: the grid has to render something.
    @Test("unreadable stored values fall back to the default")
    func tolerantDecode() {
        #expect(LibrarySort(storedValue: nil) == .default)
        #expect(LibrarySort(storedValue: "") == .default)
        #expect(LibrarySort(storedValue: "fileSize:desc") == .default)
        #expect(LibrarySort(storedValue: ":::") == .default)
    }

    /// A key from a newer build arrives without its direction only if the format changes; a known key
    /// without one still has to land on that key's natural direction rather than ascending-by-accident.
    @Test("a stored key without a direction takes the key's natural one")
    func directionlessValue() {
        #expect(LibrarySort(storedValue: "releaseDate") == LibrarySort(key: .releaseDate, descending: true))
        #expect(LibrarySort(storedValue: "title") == LibrarySort(key: .title, descending: false))
    }

    @Test("picking the active key flips it, picking another adopts its natural direction")
    func toggling() {
        let titleAscending = LibrarySort(key: .title, descending: false)
        #expect(titleAscending.toggled(to: .title) == LibrarySort(key: .title, descending: true))
        #expect(titleAscending.toggled(to: .rating) == LibrarySort(key: .rating, descending: true))
        #expect(titleAscending.toggled(to: .rating).toggled(to: .rating)
                == LibrarySort(key: .rating, descending: false))
    }

    @Test("direction wording is specific to the key")
    func directionWordingDiffers() {
        #expect(LibrarySortKey.title.localizedDirection(descending: false)
                != LibrarySortKey.rating.localizedDirection(descending: false))
    }

    @Test("the mobile alphabet follows displayed Russian titles, including Ё and Й")
    func mobileRussianOrder() throws {
        let expected = ["2 фильма", "Акт 2", "Акт 10", "Ель", "«Ёж»", "Жук", "Зенит", "Ива", "Йод", "Яма", "Alien"]
        let items = try expected.reversed().enumerated().map { index, name in
            let data = try JSONSerialization.data(withJSONObject: [
                "Id": "\(index)", "Type": "Movie", "Name": name, "SortName": "English \(index)"
            ])
            return try JSONDecoder().decode(JellyfinItem.self, from: data)
        }
        #expect(RussianLibraryTitles.sorted(items, descending: false).map(\.name) == expected)
        #expect(RussianLibraryTitles.sorted(items, descending: true).map(\.name) == Array(expected.reversed()))
        #expect(RussianLibraryTitles.letter(for: "«Ёж»") == "Ё")
    }

    #if os(tvOS)
    @Test("the TV rail follows displayed names, skips empty letters and jumps to the first result")
    @MainActor
    func tvLibraryLetters() throws {
        let names = ["42", "Яма", "Zebra", "Жук", "Йод", "Ива", "Акт 10", "«Ёж»", "ель", "Акт 2", "Alien", "«7 дней»"]
        let movies = try names.enumerated().map { index, name in
            let data = try JSONSerialization.data(withJSONObject: [
                "Id": String(index), "Type": "Movie", "Name": name, "SortName": "Z \(index)"
            ])
            return try JSONDecoder().decode(JellyfinItem.self, from: data)
        }
        let index = LibraryTitleIndex(movies, descending: false)
        #expect(index.letters == ["#", "А", "Е", "Ё", "Ж", "И", "Й", "Я", "A", "Z"])
        #expect(index.items.map(\.name) == ["«7 дней»", "42", "Акт 2", "Акт 10", "ель", "«Ёж»", "Жук", "Ива",
                                           "Йод", "Яма", "Alien", "Zebra"])
        #expect(index.firstPosition(for: "#") == 0)
        #expect(index.firstPosition(for: "Ё") == 5)
        #expect(index.firstPosition(for: "Б") == nil)
        #expect(index.firstPosition(for: "А") == 2)
        #expect(index.firstPosition(for: "A") == 10)
        #expect(index.item(withKey: movies[4].originKey)?.name == "Йод")
        let reverse = LibraryTitleIndex(movies, descending: true)
        #expect(reverse.letters == ["#", "Я", "Й", "И", "Ж", "Ё", "Е", "А", "Z", "A"])
        #expect(reverse.items.first?.name == "42")
        #expect(reverse.firstPosition(for: "А") == 8)
        #expect(reverse.items[8].name == "Акт 10")
        #expect(LibraryTitleIndex([], descending: true).letters.isEmpty)
    }

    @Test("the TV index stays in the gutter beside the visible part of the grid")
    func tvLibraryAlphabetLayout() {
        let viewport = CGSize(width: 1920, height: 1080)
        let grid = CGRect(x: 108, y: 380, width: 1656, height: 4800)
        let first = TVLibraryAlphabetLayout(grid: grid, viewport: viewport, count: 60, selection: 0)
        #expect(first.frame.midX == (grid.maxX + viewport.width) / 2)
        #expect(first.frame.midY == (grid.minY + viewport.height - 34) / 2)
        #expect(first.frame.minX > grid.maxX)
        #expect(first.frame.minY >= grid.minY)
        #expect(first.frame.maxY <= viewport.height - 34)
        #expect(first.visible.lowerBound == 0)
        #expect(first.visible.count == 14)

        let more = TVLibraryAlphabetLayout(grid: grid.offsetBy(dx: 0, dy: -610), viewport: viewport,
                                           count: 60, selection: 33)
        #expect(more.frame.midX == first.frame.midX)
        #expect(more.frame.midY == viewport.height / 2)
        #expect(more.visible.count > first.visible.count)
        #expect(more.visible.contains(33) && more.visible.contains(34))
    }

    @Test("one window follows every initial without wrapping or moving the strip")
    func tvAlphabetFollowsSelection() {
        let viewport = CGSize(width: 1920, height: 1080)
        let grid = CGRect(x: 108, y: -120, width: 1656, height: 2600)
        let first = TVLibraryAlphabetLayout(grid: grid, viewport: viewport, count: 60, selection: 0)
        var previous = first.visible
        for index in 0..<60 {
            let item = TVLibraryAlphabetLayout(grid: grid, viewport: viewport, count: 60, selection: index)
            #expect(item.frame == first.frame)
            #expect(item.visible.contains(index))
            #expect(item.visible.count == first.visible.count)
            #expect((0...1).contains(item.visible.lowerBound - previous.lowerBound))
            previous = item.visible
        }
        #expect(previous.upperBound == 60)
    }

    @Test("a short TV index is centred on the posters and disappears when no row fits")
    func tvAlphabetShortGrid() {
        let viewport = CGSize(width: 1920, height: 1080)
        let grid = CGRect(x: 108, y: 355, width: 1656, height: 388)
        let short = TVLibraryAlphabetLayout(grid: grid, viewport: viewport, count: 3, selection: 1)
        #expect(short.visible == 0..<3)
        #expect(short.frame.midY == grid.midY)
        #expect(TVLibraryAlphabetLayout(grid: grid, viewport: viewport, count: 0, selection: 0).visible.isEmpty)
        let hidden = grid.offsetBy(dx: 0, dy: 680)
        #expect(TVLibraryAlphabetLayout(grid: hidden, viewport: viewport, count: 60, selection: 9).frame == .zero)
    }

    @Test("the selected TV library filter is white even before the remote reaches it")
    @MainActor
    func tvLibraryFilterSelection() {
        let selected = TVLibraryFilterPill(isSelected: true)
        #expect(selected.fill == .white)
        #expect(selected.foreground == .black)
        let inactive = TVLibraryFilterPill()
        #expect(inactive.fill == nil)
        #expect(inactive.foreground == .primary)
    }

    @Test("a restored TV sort selects the menu only when no shortcut matches")
    func tvLibraryInitialSortMenu() {
        #expect(!LibrarySort.newest.selectsMenuOnEntry(isCollection: false))
        #expect(!LibrarySort.default.selectsMenuOnEntry(isCollection: false))
        #expect(!LibrarySort.default.selectsMenuOnEntry(isCollection: true))
        #expect(LibrarySort.newest.selectsMenuOnEntry(isCollection: true))
        #expect(LibrarySort.default.toggled(to: .title).selectsMenuOnEntry(isCollection: false))
        #expect(LibrarySort.default.toggled(to: .dateAdded).selectsMenuOnEntry(isCollection: false))
        #expect(LibrarySort.default.toggled(to: .rating).selectsMenuOnEntry(isCollection: false))
    }
    #endif

    @Test("scroll markers follow the visible titles in grid order, with distinct servers")
    @MainActor
    func visibleAlphabeticalTitles() throws {
        let movies = try ["Ёж", "Бег", "Яма"].enumerated().map { offset, name in
            let data = try JSONSerialization.data(withJSONObject: [
                "Id": "same-item", "Type": "Movie", "Name": name
            ])
            return try JSONDecoder().decode(JellyfinItem.self, from: data).stamped(serverID: "server-\(offset)")
        }
        let visible: Set<String> = [movies[0].originKey, movies[1].originKey, "missing"]
        let forward = LibraryTitleIndex(movies, descending: false)
        let reverse = LibraryTitleIndex(movies, descending: true)
        #expect(forward.visible(visible).map(\.name) == ["Бег", "Ёж"])
        #expect(reverse.visible(visible).map(\.name) == ["Ёж", "Бег"])
        #expect(forward.visible([]).isEmpty)
    }
}

@MainActor
struct LibraryTitleResultsCacheTests {
    private let scope = FilterCacheScope(key: "films", identity: CacheIdentity(serverID: "server", userID: "profile"))

    private func key(_ query: ItemQuery, userID: String = "profile") -> LibraryTitleResultsCache.Key {
        LibraryTitleResultsCache.Key(
            scope: scope,
            sources: [.init(identity: CacheIdentity(serverID: scope.identity.serverID, userID: userID),
                            queryItems: query.toQueryItems())],
            hidesAudioPlaylists: false
        )
    }

    @Test func aPreviousResultOnlySeedsTheSameQueryAndSourceProfile() throws {
        let data = Data(#"{"Id":"1","Name":"One","Type":"Movie"}"#.utf8)
        let item = try JSONDecoder().decode(JellyfinItem.self, from: data)
        var query = ItemQuery(parentID: "films", sortBy: "SortName", sortOrder: "Ascending", filters: ["IsUnplayed"], fields: "")
        let original = key(query)
        var cache = LibraryTitleResultsCache()
        cache.store([item], for: original, limit: 200)

        #expect(cache[key(query)]?.items.map(\.id) == ["1"])
        #expect(cache[key(query, userID: "other-profile")] == nil)
        query.parentID = "other-library"
        #expect(cache[key(query)] == nil)
        query.parentID = "films"
        query.sortOrder = "Descending"
        #expect(cache[key(query)] == nil)
        query.sortOrder = "Ascending"
        query.filters = ["IsPlayed"]
        #expect(cache[key(query)] == nil)
    }

    @Test func snapshotsKeepOnePageAndCanRepresentAnEmptyResult() throws {
        let items = try ["1", "2"].map { id in
            let data = Data(#"{"Id":"\#(id)","Name":"Title","Type":"Movie"}"#.utf8)
            return try JSONDecoder().decode(JellyfinItem.self, from: data)
        }
        let original = key(ItemQuery(fields: ""))
        var cache = LibraryTitleResultsCache()
        cache.store(items, for: original, limit: 1)
        #expect(cache[original]?.items.map(\.id) == ["1"])
        #expect(cache[original]?.isComplete == false)

        cache.store([], for: original, limit: 1)
        #expect(cache[original]?.items.isEmpty == true)
        #expect(cache[original]?.isComplete == true)

        for year in 2020..<2024 {
            cache.store([], for: key(ItemQuery(fields: "", years: [year])), limit: 1)
        }
        #expect(cache[original] == nil)

        let newest = key(ItemQuery(fields: "", years: [2023]))
        #expect(cache[newest]?.isComplete == true)
        let revision = cache.revision
        cache.invalidate()
        #expect(cache[newest] == nil)
        #expect(cache.revision != revision)
    }
}

/// The per-server store behind the picker, including the shape `collectServerPayload` publishes.
struct LibrarySortStoreTests {

    private func scope(_ key: String, serverID: String) -> LibrarySortScope {
        LibrarySortScope(scope: serverID, key: key)
    }

    private func cleanUp(serverID: String) {
        for (key, _) in UserDefaults.standard.dictionaryRepresentation()
        where key.hasPrefix("librarySort.\(serverID).") {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    @Test("an untouched scope reads as the default")
    func untouchedScope() {
        let serverID = "test-\(UUID().uuidString)"
        defer { cleanUp(serverID: serverID) }
        #expect(LibrarySortStore.sort(scope("library-1", serverID: serverID)) == .default)
    }

    @Test("the library fallback applies until the viewer has saved an order")
    func fallbackBeforeSavedSort() {
        let serverID = "test-\(UUID().uuidString)"
        defer { cleanUp(serverID: serverID) }
        let movies = LibrarySortScope.library(id: "movies", scope: serverID)
        let newest = LibrarySort(key: .releaseDate, descending: true)

        #expect(LibrarySortStore.sort(movies, fallback: newest) == newest)
        LibrarySortStore.setSort(.default, scope: movies)
        #expect(LibrarySortStore.sort(movies, fallback: newest) == .default)
    }

    @Test("scopes on the same server stay independent")
    func scopesAreIndependent() {
        let serverID = "test-\(UUID().uuidString)"
        defer { cleanUp(serverID: serverID) }
        let movies = LibrarySortScope.library(id: "movies", scope: serverID)
        let shows = LibrarySortScope.library(id: "shows", scope: serverID)

        LibrarySortStore.setSort(LibrarySort(key: .dateAdded, descending: true), scope: movies)

        #expect(LibrarySortStore.sort(movies) == LibrarySort(key: .dateAdded, descending: true))
        #expect(LibrarySortStore.sort(shows) == .default)
    }

    @Test("two servers do not share a scope key")
    func serversAreIndependent() {
        let serverA = "test-\(UUID().uuidString)"
        let serverB = "test-\(UUID().uuidString)"
        defer { cleanUp(serverID: serverA); cleanUp(serverID: serverB) }

        LibrarySortStore.setSort(
            LibrarySort(key: .runtime, descending: false),
            scope: .library(id: "movies", scope: serverA)
        )

        #expect(LibrarySortStore.sort(.library(id: "movies", scope: serverB)) == .default)
        #expect(LibrarySortStore.allSorts(scope: serverB).isEmpty)
    }

    /// The default is written out rather than removed: collect publishes the whole map, so a removed
    /// entry would read as "never touched" and let a stale remote value win the reset.
    @Test("resetting to the default still publishes an entry")
    func resetIsPublished() {
        let serverID = "test-\(UUID().uuidString)"
        defer { cleanUp(serverID: serverID) }
        let movies = LibrarySortScope.library(id: "movies", scope: serverID)

        LibrarySortStore.setSort(LibrarySort(key: .rating, descending: true), scope: movies)
        LibrarySortStore.setSort(.default, scope: movies)

        #expect(LibrarySortStore.allSorts(scope: serverID)["library-movies"] == LibrarySort.default.storageValue)
    }

    @Test("a payload's map applies per scope and leaves unmentioned tiles alone")
    func applyMergesPerScope() {
        let serverID = "test-\(UUID().uuidString)"
        defer { cleanUp(serverID: serverID) }
        let movies = LibrarySortScope.library(id: "movies", scope: serverID)
        let shows = LibrarySortScope.library(id: "shows", scope: serverID)
        LibrarySortStore.setSort(LibrarySort(key: .runtime, descending: true), scope: shows)

        LibrarySortStore.applySorts(
            ["library-movies": LibrarySort(key: .releaseDate, descending: true).storageValue],
            scope: serverID
        )

        #expect(LibrarySortStore.sort(movies) == LibrarySort(key: .releaseDate, descending: true))
        #expect(LibrarySortStore.sort(shows) == LibrarySort(key: .runtime, descending: true))
    }

    @Test("collect and apply round-trip a server's whole map")
    func collectApplyRoundTrip() {
        let source = "test-\(UUID().uuidString)"
        let target = "test-\(UUID().uuidString)"
        defer { cleanUp(serverID: source); cleanUp(serverID: target) }

        LibrarySortStore.setSort(
            LibrarySort(key: .dateAdded, descending: true), scope: .library(id: "movies", scope: source)
        )
        LibrarySortStore.setSort(
            LibrarySort(key: .title, descending: true), scope: .genre(name: "Sci-Fi", scope: source)
        )

        LibrarySortStore.applySorts(LibrarySortStore.allSorts(scope: source), scope: target)

        #expect(LibrarySortStore.sort(.library(id: "movies", scope: target))
                == LibrarySort(key: .dateAdded, descending: true))
        #expect(LibrarySortStore.sort(.genre(name: "Sci-Fi", scope: target))
                == LibrarySort(key: .title, descending: true))
    }
}

/// The cloud mirror of the sort map, sharing `HomeRowsSyncState` with the home-row settings.
struct LibrarySortSyncTests {
    /// The field is optional so payloads written by older builds still decode; a non-optional
    /// addition would fail the whole ServerSyncPayload and drop the server from sync.
    @Test func decodesPayloadWrittenBeforeTheFieldExisted() throws {
        let legacy = Data(#"{"mergeCWNextUp":true,"rewatchNextUp":false}"#.utf8)
        let decoded = try JSONDecoder().decode(HomeRowsSyncState.self, from: legacy)
        #expect(decoded.librarySorts == nil)
    }

    @Test func roundTripsTheSortMap() throws {
        let state = HomeRowsSyncState(
            configsJSON: nil,
            mergeCWNextUp: false,
            rewatchNextUp: false,
            collectionGrouping: nil,
            librarySorts: ["library-movies": "dateAdded:desc", "genre-Sci-Fi": "title:asc"]
        )
        let decoded = try JSONDecoder().decode(
            HomeRowsSyncState.self, from: try JSONEncoder().encode(state)
        )
        #expect(decoded == state)
    }
}
