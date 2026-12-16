import Testing
import Foundation
@testable import Mediaflow

/// upstream #116. FilterCache keys used to carry no identity, and correctness was held up by
/// `clearAll()` on every server and every profile switch, which threw away both sides of the hop.
/// These pin the replacement: the identity is in the filename, eviction reaches exactly as far as
/// the event that caused it, the directory is bounded by identity count instead of emptied, and a
/// directory written by the previous filename format leaves nothing unreachable behind.
struct FilterCacheScopingTests {
    private static let a1 = CacheIdentity(serverID: "serverA", userID: "user1")
    private static let a2 = CacheIdentity(serverID: "serverA", userID: "user2")
    private static let b1 = CacheIdentity(serverID: "serverB", userID: "user1")

    private func makeCache() -> (cache: FilterCache, directory: URL) {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("FilterCacheScoping-\(UUID().uuidString)", isDirectory: true)
        return (FilterCache(directory: directory), directory)
    }

    private func item(_ id: String) -> JellyfinItem {
        JellyfinItem(seriesStub: id, name: id)
    }

    private func fileNames(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    /// Backdates every file belonging to one identity, so the trim's recency ranking is testable
    /// without sleeping. Matches on the filename shape the trim itself parses.
    private func stamp(_ identity: CacheIdentity, in directory: URL, to date: Date) {
        let marker = ".\(identity.serverID).\(identity.userID)."
        for name in fileNames(in: directory) where name.contains(marker) {
            try? FileManager.default.setAttributes(
                [.modificationDate: date],
                ofItemAtPath: directory.appendingPathComponent(name).path
            )
        }
    }

    // MARK: - Key shape

    /// The one real collision in the old scheme: `Home.genre(name:)` is keyed by a human name, so
    /// "Action" on two servers was literally the same file.
    @Test func oneGenreNameOnTwoServersIsTwoEntries() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }

        let key = FilterCacheKey.Home.genre(name: "Action")
        cache.setHomeFilterItems([item("a")], filterKey: key, identity: Self.a1)
        cache.setHomeFilterItems([item("b1"), item("b2")], filterKey: key, identity: Self.b1)

        #expect(cache.homeFilterItems(filterKey: key, identity: Self.a1)?.map(\.id) == ["a"])
        #expect(cache.homeFilterItems(filterKey: key, identity: Self.b1)?.map(\.id) == ["b1", "b2"])
    }

    /// Two profiles on one server carry different library permissions and watched flags, so they
    /// are as separate as two servers are.
    @Test func twoProfilesOnOneServerAreTwoEntries() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }

        let key = FilterCacheKey.Home.library(id: "lib1", grouping: .system)
        cache.setHomeFilterItems([item("one")], filterKey: key, identity: Self.a1)
        cache.setHomeFilterItems([item("two")], filterKey: key, identity: Self.a2)

        #expect(cache.homeFilterItems(filterKey: key, identity: Self.a1)?.map(\.id) == ["one"])
        #expect(cache.homeFilterItems(filterKey: key, identity: Self.a2)?.map(\.id) == ["two"])
    }

    @Test func searchDiscoveryShelvesRestoreIndependentlyAndOnlyForTheirProfile() throws {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fetchedAt = Date(timeIntervalSince1970: 1_000_000)
        cache.setSearchShelf(.init(fetchedAt: fetchedAt, items: [item("suggestion")]), shelf: .watchNext, identity: Self.a1)
        cache.setSearchShelf(.init(fetchedAt: fetchedAt, items: [item("ranked")]), shelf: .monthlyPopular, identity: Self.a1)

        let restarted = FilterCache(directory: directory)
        let watchNext = try #require(restarted.searchShelf(.watchNext, identity: Self.a1))
        let popular = try #require(restarted.searchShelf(.monthlyPopular, identity: Self.a1))
        #expect(watchNext.items.map(\.id) == ["suggestion"])
        #expect(popular.items.map(\.id) == ["ranked"])
        #expect(restarted.searchShelf(.watchNext, identity: Self.a2) == nil)
        #expect(restarted.searchShelf(.monthlyPopular, identity: Self.b1) == nil)

        let later = fetchedAt.addingTimeInterval(30 * 60)
        #expect(!watchNext.isFresh(for: .watchNext, at: later))
        #expect(watchNext.canDisplay(at: later))
        #expect(popular.isFresh(for: .monthlyPopular, at: later))
        #expect(!popular.canDisplay(at: fetchedAt.addingTimeInterval(7 * 86_400)))

        restarted.removeSearchShelf(.monthlyPopular, identity: Self.a1)
        #expect(restarted.searchShelf(.monthlyPopular, identity: Self.a1) == nil)
        #expect(restarted.searchShelf(.watchNext, identity: Self.a1)?.items.map(\.id) == ["suggestion"])
    }

    @Test func preparedGenreCatalogPersistsAndRefreshesInItsOwnScope() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let scope = FacetScope(parentID: "movies", includeItemTypes: [.movie])
        let action = NamedItem(id: "a", name: "Action")
        let alias = NamedItem(id: "b", name: "боевик")
        let initial = cache.prepareGenreCatalog(.init(originals: [action, alias]), identity: Self.a1, scope: scope, russian: true)
        let restarted = FilterCache(directory: directory)
        #expect(restarted.genreCatalog(identity: Self.a1, scope: scope, russian: true) == initial)
        #expect(restarted.prepareGenreCatalog(.init(originals: [alias, action]), identity: Self.a1, scope: scope, russian: true) == initial)
        #expect(restarted.genreCatalog(identity: Self.a2, scope: scope, russian: true) == nil)
        #expect(restarted.genreCatalog(identity: Self.a1, russian: true) == nil)
        #expect(restarted.genreCatalog(identity: Self.a1, scope: scope, russian: false) == nil)

        let refreshed = restarted.prepareGenreCatalog(.init(originals: [action, NamedItem(id: "c", name: "TV Movie")]),
                                                      identity: Self.a1, scope: scope, russian: true)
        #expect(refreshed.map(\.name) == ["Боевик", "Телефильм"])
        #expect(refreshed.first?.sources == [action])
        #expect(restarted.genreCatalog(identity: Self.a1, scope: scope, russian: true) == refreshed)
        restarted.evict(identity: Self.a1)
        #expect(restarted.genreCatalog(identity: Self.a1, scope: scope, russian: true) == nil)
    }

    @Test func supplementalGenresSurviveAnUnavailableReplyUntilConfirmedAbsent() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let originals = [NamedItem(id: "a", name: "Action")]
        let supplemental = GenreCatalogSource(originals: originals, legacyNames: ["вестерн"], taggedGenres: [.anime, .musical])
        let initial = cache.prepareGenreCatalog(supplemental, identity: Self.a1, russian: true)
        #expect(initial.map(\.name) == ["Аниме", "Боевик", "Вестерн", "Мюзикл"])

        let restarted = FilterCache(directory: directory)
        #expect(restarted.prepareGenreCatalog(.init(originals: originals), identity: Self.a1, russian: true) == initial)
        let empty = GenreCatalogSource(originals: originals, legacyNames: [], taggedGenres: [])
        let refreshed = restarted.prepareGenreCatalog(empty, identity: Self.a1, russian: true)
        #expect(refreshed.map(\.name) == ["Боевик"])
    }

    @Test func oldGenreCatalogHidesSuspenseOnItsFirstOfflineRead() throws {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldPayload = Data(#"""
        {"originals":[{"Id":"s","Name":"Suspense"}],"hasTaggedAnime":true,
         "catalog":[{"name":"Суспенсе","sources":[{"Id":"s","Name":"Suspense"}]}]}
        """#.utf8)
        try oldPayload.write(to: directory.appendingPathComponent("v2.genres.serverA.user1.ru1%2Fall.json"))
        #expect(cache.genreCatalog(identity: Self.a1, russian: true)?.map(\.name) == ["Аниме"])
    }

    @Test func searchGenreArtworkSurvivesRestartAndChecksItsSourcesAndProfile() throws {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sources = [NamedItem(id: "a", name: "Action"), NamedItem(id: "b", name: "Боевик")]
        let genre = JellyfinGenre(name: "Боевик", sources: sources)
        let posters = [GenreTilePick.Artwork(itemID: "movie", imageType: .primary, tag: "image-version", fallbackBackdropTag: "background")]
        let writtenAt = Date(timeIntervalSince1970: 1_000_000)
        cache.setSearchGenreArtwork(posters, for: genre, identity: Self.a1, fetchedAt: writtenAt)

        let reopened = FilterCache(directory: directory)
        let reordered = JellyfinGenre(name: genre.name, sources: Array(sources.reversed()))
        let stored = try #require(reopened.searchGenreArtwork(for: reordered, identity: Self.a1))
        #expect(stored.posters == posters)
        #expect(stored.isFresh(at: writtenAt.addingTimeInterval(86_400)))
        #expect(!stored.isFresh(at: writtenAt.addingTimeInterval(8 * 86_400)))
        #expect(reopened.searchGenreArtwork(for: genre, identity: Self.a2) == nil)
        let changed = JellyfinGenre(name: genre.name, sources: [sources[0]])
        #expect(reopened.searchGenreArtwork(for: changed, identity: Self.a1) == nil)
        reopened.evict(identity: Self.a1)
        #expect(reopened.searchGenreArtwork(for: genre, identity: Self.a1) == nil)
    }

    @Test func searchGenrePosterBytesSurviveRestartAndFollowTheSelectedVersion() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let genre = JellyfinGenre(name: "Western", sources: [NamedItem(id: "g", name: "Western")])
        let artwork = GenreTilePick.Artwork(itemID: "movie", imageType: .primary, tag: "old")
        let replacement = GenreTilePick.Artwork(itemID: "movie", imageType: .primary, tag: "new")

        func key(_ artwork: GenreTilePick.Artwork, identity: CacheIdentity = FilterCacheScopingTests.a1,
                 width: Int = 640) -> FilterCache.SearchGenrePosterKey {
            .init(identity: identity, genreID: genre.id, slot: 0, artwork: artwork, width: width)
        }

        let oldBytes = Data([1, 2, 3])
        cache.setSearchGenreArtwork([artwork], for: genre, identity: Self.a1)
        cache.setSearchGenrePoster(oldBytes, for: key(artwork))

        let reopened = FilterCache(directory: directory)
        #expect(reopened.searchGenrePoster(for: key(artwork)) == oldBytes)
        #expect(reopened.searchGenrePoster(for: key(artwork, identity: Self.a2)) == nil)
        #expect(reopened.searchGenrePoster(for: key(artwork, width: 320)) == nil)
        #expect(reopened.searchGenrePoster(for: key(replacement)) == nil)

        let newBytes = Data([4, 5, 6])
        reopened.setSearchGenreArtwork([replacement], for: genre, identity: Self.a1)
        reopened.setSearchGenrePoster(newBytes, for: key(replacement))
        reopened.setSearchGenrePoster(oldBytes, for: key(artwork))
        #expect(reopened.searchGenrePoster(for: key(replacement)) == newBytes)
        #expect(reopened.searchGenrePoster(for: key(artwork)) == nil)

        reopened.evict(identity: Self.a1)
        #expect(reopened.searchGenrePoster(for: key(replacement)) == nil)
    }

    @Test func oldIncompleteSearchCoverIsKeptVisibleWhileASecondImageIsChecked() throws {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sources = [NamedItem(id: "", name: "Western")]
        let genre = JellyfinGenre(name: "Western", sources: sources)
        let oldPayload = Data(#"""
        {"sources":[{"Id":"","Name":"Western"}],"fetchedAt":100,"selectionVersion":2,
         "posters":[{"itemID":"first","imageType":"Primary","tag":"1"}]}
        """#.utf8)
        try oldPayload.write(to: directory.appendingPathComponent("v2.searchGenreArtwork1.serverA.user1.western.json"))
        let cached = try #require(cache.searchGenreArtwork(for: genre, identity: Self.a1))
        #expect(cached.posters.map(\.itemID) == ["first"])
        #expect(!cached.isFresh(at: Date(timeIntervalSinceReferenceDate: 101)))
    }

    @Test func previousPreparedCatalogAddsMissingAliasesOnItsFirstRead() throws {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldPayload = Data(#"""
        {"source":{"originals":[{"Id":"w","Name":"Western"}]},
         "catalog":[{"name":"Вестерн","sources":[{"Id":"w","Name":"Western"}]}]}
        """#.utf8)
        try oldPayload.write(to: directory.appendingPathComponent("v2.genres.serverA.user1.ru1%2Fall.json"))
        let western = try #require(cache.genreCatalog(identity: Self.a1, russian: true)?.first)
        #expect(western.name == "Вестерн")
        #expect(western.sourceNames.contains("вестерн"))
        #expect(JellyfinGenre.ids(in: western.sources) == nil)
    }

    /// The two slices share the key space by construction (a genre name and a catalog id could
    /// collide), so the slice stays in the filename ahead of the identity.
    @Test func theTwoSlicesDoNotShareAFile() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }

        cache.setHomeFilterItems([item("home")], filterKey: "shared", identity: Self.a1)
        cache.setCatalogPage([], totalPages: 7, filterKey: "shared", identity: Self.a1)

        #expect(cache.homeFilterItems(filterKey: "shared", identity: Self.a1)?.map(\.id) == ["home"])
        #expect(cache.catalogPage(filterKey: "shared", identity: Self.a1)?.totalPages == 7)
    }

    /// The layout the eviction and trim parses depend on. Pinned because a change here silently
    /// turns every existing entry unreachable, which reads as "the cache stopped working".
    @Test func theFilenameCarriesFormatSliceAndIdentity() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }

        cache.setHomeFilterItems([item("a")], filterKey: FilterCacheKey.Home.genre(name: "Action", russian: false), identity: Self.a1)

        #expect(fileNames(in: directory) == ["v2.homeItems.serverA.user1.home-genre-Action.json"])
    }

    /// A genre name may hold a "." ("Marvel Studios 2.0"), and "." separates the filename segments.
    /// The key is therefore encoded without it, else the identity parse reads part of the key as
    /// the server and the entry escapes every eviction that should reach it.
    @Test func aKeyHoldingADotStillBelongsToItsIdentity() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }

        let key = FilterCacheKey.Home.genre(name: "Marvel Studios 2.0")
        cache.setHomeFilterItems([item("a")], filterKey: key, identity: Self.a1)
        #expect(cache.homeFilterItems(filterKey: key, identity: Self.a1)?.count == 1)

        cache.evict(identity: Self.b1)
        #expect(cache.homeFilterItems(filterKey: key, identity: Self.a1) != nil)

        cache.evict(identity: Self.a1)
        #expect(cache.homeFilterItems(filterKey: key, identity: Self.a1) == nil)
    }

    /// A "/" ("Action/Adventure") would become a path separator and the write would fail inside a
    /// `try?` into a permanent silent miss.
    @Test func aKeyHoldingASlashRoundTrips() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }

        let key = FilterCacheKey.Home.genre(name: "Action/Adventure")
        cache.setHomeFilterItems([item("a")], filterKey: key, identity: Self.a1)

        #expect(cache.homeFilterItems(filterKey: key, identity: Self.a1)?.map(\.id) == ["a"])
        #expect(fileNames(in: directory).count == 1)
    }

    // MARK: - Eviction reach

    /// Removing a profile takes its entries and nothing else: the sibling profile on the same box
    /// keeps its rows, and so does the same user id on another server.
    @Test func evictingOneIdentityLeavesItsNeighboursStanding() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }

        for identity in [Self.a1, Self.a2, Self.b1] {
            cache.setHomeFilterItems([item("x")], filterKey: "k", identity: identity)
            cache.setCatalogPage([], totalPages: 1, filterKey: "k", identity: identity)
        }

        cache.evict(identity: Self.a1)

        #expect(cache.homeFilterItems(filterKey: "k", identity: Self.a1) == nil)
        #expect(cache.catalogPage(filterKey: "k", identity: Self.a1) == nil)
        #expect(cache.homeFilterItems(filterKey: "k", identity: Self.a2) != nil)
        #expect(cache.homeFilterItems(filterKey: "k", identity: Self.b1) != nil)
    }

    /// Deleting an item and removing a server are both server-wide facts: every profile on that box
    /// loses its cached grids, no profile on another box does.
    @Test func evictingOneServerTakesEveryProfileOnIt() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }

        for identity in [Self.a1, Self.a2, Self.b1] {
            cache.setHomeFilterItems([item("x")], filterKey: "k", identity: identity)
            cache.setCatalogPage([], totalPages: 1, filterKey: "k", identity: identity)
        }

        cache.evict(serverID: "serverA")

        #expect(cache.homeFilterItems(filterKey: "k", identity: Self.a1) == nil)
        #expect(cache.homeFilterItems(filterKey: "k", identity: Self.a2) == nil)
        #expect(cache.catalogPage(filterKey: "k", identity: Self.a2) == nil)
        #expect(cache.homeFilterItems(filterKey: "k", identity: Self.b1) != nil)
        #expect(cache.catalogPage(filterKey: "k", identity: Self.b1) != nil)
    }

    /// The factory reset keeps its reach: nothing readable survives it, whatever wrote it.
    @Test func clearAllLeavesNothing() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }

        for identity in [Self.a1, Self.a2, Self.b1] {
            cache.setHomeFilterItems([item("x")], filterKey: "k", identity: identity)
        }
        try? Data().write(to: directory.appendingPathComponent("homeItems.legacy.json"))

        cache.clearAll()

        #expect(fileNames(in: directory).isEmpty)
    }

    // MARK: - Migration

    /// Files from before the scoping are unreachable the moment readers ask for scoped keys, so the
    /// sweep deletes what no longer parses rather than leaving a directory that only grows. The
    /// format marker is what makes that exact: a legacy key holding two dots also splits into
    /// enough segments, and would otherwise be mistaken for an identity that never existed.
    @Test func theSweepDropsEveryPreScopingFile() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }

        cache.setHomeFilterItems([item("keep")], filterKey: "k", identity: Self.a1)
        for legacy in [
            "homeItems.home-genre-Action.json",
            "homeItems.home-genre-Dr.%20Who%20Jr.%20Show.json",
            "smart.337-DE.json",
            "catalog.movieGenre-28.json",
        ] {
            try? Data("{}".utf8).write(to: directory.appendingPathComponent(legacy))
        }

        cache.migrateAndTrim(keeping: nil)

        #expect(fileNames(in: directory) == ["v2.homeItems.serverA.user1.k.json"])
        #expect(cache.homeFilterItems(filterKey: "k", identity: Self.a1)?.map(\.id) == ["keep"])
    }

    // MARK: - Identity limit

    /// Without the bulk wipes the directory grows per identity, so the trim is the only bound left.
    @Test func theTrimKeepsTheMostRecentlyWrittenIdentities() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }

        let overflow = FilterCache.identityLimit + 2
        var identities: [CacheIdentity] = []
        for index in 0..<overflow {
            let identity = CacheIdentity(serverID: "server\(index)", userID: "user\(index)")
            identities.append(identity)
            cache.setHomeFilterItems([item("x")], filterKey: "k", identity: identity)
            // Oldest first: index 0 is the least recently written.
            stamp(identity, in: directory, to: Date(timeIntervalSince1970: 1_000 + Double(index)))
        }

        cache.migrateAndTrim(keeping: nil)

        let survivors = identities.filter { cache.homeFilterItems(filterKey: "k", identity: $0) != nil }
        #expect(survivors.count == FilterCache.identityLimit)
        #expect(!survivors.contains(identities[0]))
        #expect(!survivors.contains(identities[1]))
        #expect(survivors.contains(identities[overflow - 1]))
    }

    /// The identity being switched TO is about to be read, and its files can be older than the ones
    /// the session is leaving behind. Trimming it would hand it the loading grid this whole change
    /// exists to remove.
    @Test func theTrimNeverDropsTheIdentityBeingSwitchedTo() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }

        let overflow = FilterCache.identityLimit + 2
        var identities: [CacheIdentity] = []
        for index in 0..<overflow {
            let identity = CacheIdentity(serverID: "server\(index)", userID: "user\(index)")
            identities.append(identity)
            cache.setHomeFilterItems([item("x")], filterKey: "k", identity: identity)
            stamp(identity, in: directory, to: Date(timeIntervalSince1970: 1_000 + Double(index)))
        }

        let oldest = identities[0]
        cache.migrateAndTrim(keeping: oldest)

        let survivors = identities.filter { cache.homeFilterItems(filterKey: "k", identity: $0) != nil }
        #expect(survivors.contains(oldest))
        #expect(survivors.count == FilterCache.identityLimit)
    }

    /// Below the limit the trim is a no-op, so an ordinary two-server install never loses an entry
    /// to it.
    @Test func theTrimLeavesADirectoryUnderTheLimitAlone() {
        let (cache, directory) = makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }

        for identity in [Self.a1, Self.a2, Self.b1] {
            cache.setHomeFilterItems([item("x")], filterKey: "k", identity: identity)
        }

        cache.migrateAndTrim(keeping: Self.b1)

        #expect(fileNames(in: directory).count == 3)
    }
}
