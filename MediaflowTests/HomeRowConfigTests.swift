import Testing
import Foundation
@testable import Mediaflow

/// A fresh install and the Customize "Reset to default" button must land on the same home page.
/// Both used to diverge on multi-library servers because only reconciliation applied the
/// per-library default; now both go through `applyingSplitDefault`. These tests pin that parity,
/// and that a saved layout never gets the default applied behind its back.
@MainActor
struct HomeRowConfigTests {
    private func library(_ id: String, _ name: String, _ type: String) -> JellyfinLibrary {
        JellyfinLibrary(id: id, name: name, collectionType: type, imageTags: nil)
    }

    @Test func mobileHomeDefaultsAndAvailableSectionsMatchTheMobilePage() {
        let libraries = [
            library("m1", "Movies", "movies"), library("m2", "More movies", "movies"),
            library("c1", "Collections", "boxsets"), library("c2", "More collections", "boxsets"),
        ]
        let options = MobileHomeLayout().options(libraries: libraries)
        #expect(options.filter(\.isEnabled).map(\.section) == [
            .row(.continueWatching), .row(.nextUp), .row(.watchlist), .assistant,
            .row(.recentlyAdded), .row(.favorites), .recommendedMovies, .row(.topRatedShows), .recentlyWatched,
        ])
        let sections = Set(options.map(\.section))
        #expect(sections.isDisjoint(with: [
            .row(.myMedia), .row(.favoriteEpisodes), .row(.collections), .row(.playlists),
            .row(.allMovies), .row(.allSeries), .row(.latestMovies), .libraryLatest("c1"), .libraryLatest("c2"),
        ]))
        #expect(sections.count == options.count)
        #expect(options.first { $0.section == .row(.genres) }?.isEnabled == false)
        #expect(options.first { $0.section == .row(.upcoming) }?.isEnabled == false)
        #expect(options.first { $0.section == .requests }?.isEnabled == false)
        #expect(options.first { $0.section == .row(.recentlyReleasedShows) }?.isEnabled == false)
        #expect(options.first { $0.section == .libraryLatest("m1") }?.isEnabled == false)
    }

    @Test func emptyShelvesReappearInTheirConfiguredPositionsWithoutChangingFetches() throws {
        let server = UUID().uuidString
        let scope = ProfileKey(serverID: server, userID: "viewer").storageScope
        defer {
            UserDefaults.standard.removeObject(forKey: "mobileHomeLayout.\(scope)")
            UserDefaults.standard.removeObject(forKey: "homeMergeCWNextUp.\(scope)")
        }
        var layout = MobileHomeLayout()
        var options = layout.options(libraries: [])
        let next = try #require(options.firstIndex { $0.section == .row(.nextUp) })
        let favorites = try #require(options.firstIndex { $0.section == .row(.favorites) })
        options[favorites].isEnabled = false
        let nextOption = options.remove(at: next)
        options.insert(nextOption, at: 2)
        layout.update(options)
        layout.save(scope: scope)
        let saved = MobileHomeLayout.rawData(scope: scope)
        let vm = HomeViewModel(libraryService: JellyfinLibraryService(client: JellyfinClient()),
                               imageService: JellyfinImageService(baseURLProvider: { nil }),
                               userID: "viewer", serverID: server, surface: .mobileHome)
        func visible(watchlist: Bool = false) -> [MobileHomeSection] {
            vm.visibleMobileHomeOptions(hasWatchlist: watchlist, hasRequests: true, hasPremieres: true).map(\.section)
        }
        let title = JellyfinItem(seriesStub: "show", name: "Show")
        let plan = vm.plannedRows(from: []).map(\.type)
        #expect(plan.contains(.continueWatching) && plan.contains(.nextUp))
        #expect(!vm.mergesNextUp)
        #expect(visible() == [.assistant])

        // A disabled favorite stays hidden. Responses may arrive in any order.
        vm.rows = [HomeRowData(type: .favorites, items: [title]),
                   HomeRowData(type: .recentlyAdded, items: [title]),
                   HomeRowData(type: .nextUp, items: [])]
        #expect(visible() == [.assistant, .row(.recentlyAdded)])
        vm.rows[2].items = [title]
        vm.rows.append(HomeRowData(type: .continueWatching, items: [title]))
        #expect(visible(watchlist: true) == [.row(.continueWatching), .row(.watchlist), .row(.nextUp),
                                             .assistant, .row(.recentlyAdded)])
        let adjacent = vm.visibleMobileHomeOptions(hasWatchlist: false, hasRequests: true, hasPremieres: true)
        #expect(HomeRowConfig.canMergeNextUp(in: adjacent, at: 1))
        #expect(!HomeRowConfig.canMergeNextUp(in: adjacent, at: 0))
        let separated = vm.visibleMobileHomeOptions(hasWatchlist: true, hasRequests: true, hasPremieres: true)
        #expect(!HomeRowConfig.canMergeNextUp(in: separated, at: 2))

        // Removing the final card locally and receiving an empty server response take different paths.
        vm.rows[2].items.removeAll()
        vm.rows.removeAll { $0.type == .continueWatching }
        vm.recommendedMovies = [title]
        vm.recentlyWatched = [title]
        #expect(visible() == [.assistant, .row(.recentlyAdded), .recommendedMovies, .recentlyWatched])
        vm.recommendedMovies = []
        vm.recentlyWatched = []
        #expect(visible() == [.assistant, .row(.recentlyAdded)])
        #expect(vm.plannedRows(from: []).map(\.type) == plan)
        #expect(MobileHomeLayout.rawData(scope: scope) == saved)
    }

    @Test func emptyHomeRestoresOnlyShelvesWithTheirOwnContent() {
        let server = UUID().uuidString
        let scope = ProfileKey(serverID: server, userID: "viewer").storageScope
        defer { UserDefaults.standard.removeObject(forKey: "mobileHomeLayout.\(scope)") }
        let libraries = [library("t1", "Shows", "tvshows"), library("t2", "More shows", "tvshows")]
        var layout = MobileHomeLayout()
        var options = layout.options(libraries: libraries)
        let enabled: [MobileHomeSection] = [.requests, .row(.upcoming), .libraryLatest("t1")]
        for i in options.indices { options[i].isEnabled = enabled.contains(options[i].section) }
        layout.update(options)
        layout.save(scope: scope)
        let vm = HomeViewModel(libraryService: JellyfinLibraryService(client: JellyfinClient()),
                               imageService: JellyfinImageService(baseURLProvider: { nil }),
                               userID: "viewer", serverID: server, surface: .mobileHome)
        vm.myMediaLibraries = libraries
        func visible(requests: Bool = false, premieres: Bool = false) -> [MobileHomeSection] {
            vm.visibleMobileHomeOptions(hasWatchlist: true, hasRequests: requests, hasPremieres: premieres).map(\.section)
        }
        let title = JellyfinItem(seriesStub: "show", name: "Show")
        vm.rows = [HomeRowData(type: .libraryLatest, items: [title], libraryID: "t2")]
        #expect(visible().isEmpty)
        #expect(visible(requests: true) == [.requests])
        vm.rows.append(HomeRowData(type: .libraryLatest, items: [title], libraryID: "t1"))
        #expect(visible(requests: true, premieres: true) == enabled)
        #expect(visible(premieres: true) == [.row(.upcoming), .libraryLatest("t1")])
        vm.rows.removeAll()
        #expect(visible().isEmpty)
    }

    @Test func aTemporarilyMissingLibraryRetainsItsMobileShelfChoice() throws {
        let libraries = [library("t1", "Shows", "tvshows"), library("t2", "More shows", "tvshows")]
        var layout = MobileHomeLayout()
        var options = layout.options(libraries: libraries)
        let row = try #require(options.firstIndex { $0.section == .libraryLatest("t1") })
        options[row].isEnabled = true
        layout.update(options)
        layout.update(layout.options(libraries: []))

        let restored = try #require(layout.options(libraries: libraries).first { $0.section == .libraryLatest("t1") })
        #expect(restored.isEnabled)
        #expect(restored.fetchConfig(at: 0)?.libraryID == "t1")
    }

    @Test func reorderingMobileSectionsPersistsAndKeepsAnEnabledRequestsShelfInPlace() throws {
        var layout = MobileHomeLayout()
        var customized = layout.options(libraries: [])
        let index = try #require(customized.firstIndex { $0.section == .requests })
        var requests = customized.remove(at: index)
        requests.isEnabled = true
        customized.insert(requests, at: 2)
        layout.update(customized)
        let initial = layout.options(libraries: [])
        // Requests are hidden in Customize when the Catalog tab is disabled.
        let visible = initial.filter { $0.isEnabled && $0.section != .requests }.map(\.id)
        let moved = layout.moveEnabledSections(from: IndexSet(integer: 0), to: visible.count, visibleIDs: visible, libraries: [])
        #expect(moved)

        let scope = "mobile-reorder-\(UUID().uuidString)"
        layout.save(scope: scope)
        let restored = MobileHomeLayout.load(scope: scope).options(libraries: [])
        #expect(restored.filter(\.isEnabled).map(\.section) == [
            .row(.nextUp), .row(.watchlist), .requests, .assistant, .row(.recentlyAdded), .row(.favorites),
            .recommendedMovies, .row(.topRatedShows), .recentlyWatched, .row(.continueWatching),
        ])
        #expect(restored.filter { !$0.isEnabled }.map(\.id) == initial.filter { !$0.isEnabled }.map(\.id))
    }

    @Test func reorderingMobileSectionsKeepsTemporarilyUnavailableLibraryInPlace() throws {
        let libraries = [library("t1", "Shows", "tvshows"), library("t2", "More shows", "tvshows")]
        var layout = MobileHomeLayout()
        var options = layout.options(libraries: libraries)
        let index = try #require(options.firstIndex { $0.section == .libraryLatest("t1") })
        var hidden = options.remove(at: index)
        hidden.isEnabled = true
        options.insert(hidden, at: 1)
        layout.update(options)

        let visible = layout.options(libraries: []).filter(\.isEnabled).map(\.id)
        let fromIndex = try #require(visible.firstIndex(of: HomeRowType.recentlyAdded.rawValue))
        let moved = layout.moveEnabledSections(from: IndexSet(integer: fromIndex), to: 0, visibleIDs: visible, libraries: [])
        #expect(moved)
        let restored = layout.options(libraries: libraries).filter(\.isEnabled).map(\.section)
        #expect(Array(restored.prefix(5)) == [.row(.recentlyAdded), .libraryLatest("t1"), .row(.continueWatching),
                                            .row(.nextUp), .row(.watchlist)])
    }

    @Test func mobileCarouselFallsBackFromPreviouslyStoredOffMode() {
        let scope = "mobile-carousel-\(UUID().uuidString)"
        HomeHeroMode.setStored(.off, scope: scope)
        #expect(HomeHeroMode.stored(scope: scope, mobile: true) == .default)
        #expect(HomeHeroMode.stored(scope: scope) == .off)
    }

    @Test func carouselPickerAndHomeAgreeWhenProfileTurnedCarouselOff() {
        let scope = "home-carousel-picker-\(UUID().uuidString)"
        HomeHeroMode.setStored(.off, scope: scope)
        let mode = HomeHeroMode.storedForHome(scope: scope)
        #expect(HomeHeroMode.availableModes.contains(mode))
        #if os(iOS)
        #expect(mode == .default)
        #else
        #expect(mode == .off)
        #endif
        #expect(HomeHeroMode.rawStored(scope: scope) == HomeHeroMode.off.rawValue)
    }

    /// Reconciling the fresh-install default against a multi-library server must equal what
    /// "Reset to default" produces for the same discovered libraries.
    @Test func freshInstallMatchesResetOnMultiLibraryServer() {
        let libraries = [
            library("m1", "Movies A", "movies"),
            library("m2", "Movies B", "movies"),
            library("t1", "Shows", "tvshows"),
        ]
        let fresh = HomeRowConfig.reconciled(
            stored: HomeRowConfig.defaultConfig(), libraries: libraries, isFreshInstall: true
        )
        let reset = HomeRowConfig.resetToDefault(current: fresh)
        #expect(fresh == reset)
    }

    /// Single-library servers were already consistent; guard against regressing that.
    @Test func freshInstallMatchesResetOnSingleLibraryServer() {
        let libraries = [library("m1", "Movies", "movies")]
        let fresh = HomeRowConfig.reconciled(
            stored: HomeRowConfig.defaultConfig(), libraries: libraries, isFreshInstall: true
        )
        let reset = HomeRowConfig.resetToDefault(current: fresh)
        #expect(fresh == reset)
    }

    /// A type with several libraries opens on one row per library, standing where the aggregated
    /// row stood; the aggregated row goes off. A type with one library keeps the aggregated row.
    @Test func freshInstallSplitsATypeWithSeveralLibraries() {
        let libraries = [
            library("m1", "Movies", "movies"),
            library("m2", "TMDB Trending", "movies"),
            library("t1", "Shows", "tvshows"),
        ]
        let fresh = HomeRowConfig.reconciled(
            stored: HomeRowConfig.defaultConfig(), libraries: libraries, isFreshInstall: true
        )
        let ordered = fresh.sorted { $0.sortOrder < $1.sortOrder }

        #expect(fresh.first { $0.type == .latestMovies }?.isEnabled == false)
        #expect(fresh.first { $0.type == .latestShows }?.isEnabled == true)
        let perLibrary = fresh.filter { $0.type == .libraryLatest }
        #expect(perLibrary.map(\.libraryID) == ["m1", "m2"])
        #expect(perLibrary.allSatisfy { $0.isEnabled })

        let anchor = ordered.firstIndex { $0.type == .latestMovies }!
        #expect(ordered[anchor + 1].libraryID == "m1")
        #expect(ordered[anchor + 2].libraryID == "m2")
        #expect(ordered[anchor + 3].type == .latestShows)
        #expect(ordered.map(\.sortOrder) == Array(0..<ordered.count))
    }

    /// One movies and one shows library split nothing: the page is the plain default.
    @Test func freshInstallWithOneLibraryPerTypeKeepsTheAggregates() {
        let libraries = [library("m1", "Movies", "movies"), library("t1", "Shows", "tvshows")]
        let fresh = HomeRowConfig.reconciled(
            stored: HomeRowConfig.defaultConfig(), libraries: libraries, isFreshInstall: true
        )
        #expect(fresh == HomeRowConfig.defaultConfig())
    }

    /// A saved layout that meets a second library gets the new row switched off, so nothing on an
    /// existing Home moves.
    @Test func savedLayoutGetsNewPerLibraryRowsDisabled() {
        let libraries = [
            library("m1", "Movies A", "movies"),
            library("m2", "Movies B", "movies"),
            library("t1", "Shows A", "tvshows"),
            library("t2", "Shows B", "tvshows"),
        ]
        let saved = HomeRowConfig.reconciled(stored: HomeRowConfig.defaultConfig(), libraries: libraries)

        #expect(saved.first { $0.type == .latestMovies }?.isEnabled == true)
        #expect(saved.first { $0.type == .latestShows }?.isEnabled == true)
        let perLibrary = saved.filter { $0.type == .libraryLatest }
        #expect(perLibrary.count == 4)
        #expect(perLibrary.allSatisfy { !$0.isEnabled })
    }

    /// The fresh layout is saved by its first reconcile, and every later load reconciles it as a
    /// saved layout; that pass must leave it alone.
    @Test func freshLayoutIsStableOnTheNextReconcile() {
        let libraries = [
            library("m1", "Movies A", "movies"),
            library("m2", "Movies B", "movies"),
        ]
        let fresh = HomeRowConfig.reconciled(
            stored: HomeRowConfig.defaultConfig(), libraries: libraries, isFreshInstall: true
        )
        #expect(HomeRowConfig.reconciled(stored: fresh, libraries: libraries) == fresh)
    }

    /// Vanished libraries drop their per-library row; surviving ones keep their user toggle. Three
    /// libraries of one type, so that removing one leaves two behind and the survivors keep earning
    /// their rows (with one left they would be retired as redundant instead).
    @Test func reconcileDropsVanishedLibraryRows() {
        let libraries = [
            library("m1", "Movies A", "movies"),
            library("m2", "Movies B", "movies"),
            library("m3", "Movies C", "movies"),
        ]
        var stored = HomeRowConfig.reconciled(stored: HomeRowConfig.defaultConfig(), libraries: libraries)
        // User enables one per-library row.
        if let idx = stored.firstIndex(where: { $0.type == .libraryLatest && $0.libraryID == "m1" }) {
            stored[idx].isEnabled = true
        }
        // One library is removed server-side.
        let after = HomeRowConfig.reconciled(stored: stored, libraries: Array(libraries.prefix(2)))
        let dynamic = after.filter { $0.type == .libraryLatest }
        #expect(dynamic.map(\.libraryID) == ["m1", "m2"])
        #expect(dynamic.first?.isEnabled == true)
    }

    /// A row type added in a later app version must reach users who already have a persisted
    /// config: reconciliation used to append only `.libraryLatest`, so a new static row was
    /// unreachable short of Reset to default.
    @Test func reconcileAppendsMissingStaticRowType() {
        var stored = HomeRowConfig.defaultConfig()
        stored.removeAll { $0.type == .topRatedMovies }
        #expect(!stored.contains { $0.type == .topRatedMovies })

        let after = HomeRowConfig.reconciled(stored: stored, libraries: [])

        let restored = after.first { $0.type == .topRatedMovies }
        #expect(restored != nil)
        #expect(restored?.isEnabled == HomeRowType.topRatedMovies.defaultEnabled)
    }

    /// The appended row must not disturb what the user configured: an off-by-default row they
    /// enabled stays enabled, and nobody's sortOrder shifts.
    @Test func reconcileAppendingPreservesExistingRowState() {
        var stored = HomeRowConfig.defaultConfig()
        stored.removeAll { $0.type == .topRatedMovies }
        if let idx = stored.firstIndex(where: { $0.type == .recentlyAdded }) {
            stored[idx].isEnabled = true
        }
        if let idx = stored.firstIndex(where: { $0.type == .favorites }) {
            stored[idx].isEnabled = false
        }
        let before = stored

        let after = HomeRowConfig.reconciled(stored: stored, libraries: [])

        for old in before {
            let survivor = after.first { $0.id == old.id }
            #expect(survivor?.isEnabled == old.isEnabled)
            #expect(survivor?.sortOrder == old.sortOrder)
        }
        // Appended at the end, after the highest existing sortOrder.
        let appended = after.first { $0.type == .topRatedMovies }
        #expect((appended?.sortOrder ?? -1) > (before.map(\.sortOrder).max() ?? -1))
    }

    /// Reconciliation runs on every load; a second pass over its own output must be a no-op,
    /// else the persisted config churns and sortOrder drifts on each launch.
    @Test func reconcileIsIdempotentAfterAppending() {
        var stored = HomeRowConfig.defaultConfig()
        stored.removeAll { $0.type == .topRatedMovies }
        let libraries = [library("m1", "Movies", "movies")]

        let once = HomeRowConfig.reconciled(stored: stored, libraries: libraries)
        let twice = HomeRowConfig.reconciled(stored: once, libraries: libraries)
        #expect(once == twice)
    }
}
