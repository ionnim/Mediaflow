import Foundation

extension HomeViewModel {
    /// Runs with every Home load, so a changed mode in Customize Home lands with the row reload it
    /// already triggers. Random selections keep their picks within a session: a reshuffle on
    /// every return to the tab would swap the banner out from under someone about to tap it.
    func reloadHero() {
        let selection = currentHeroSelection
        heroTask?.cancel()
        recallHero(selection)
        if (selection.mode == .discover || selection.mode == .randomMovie),
           heroLoaded == selection, !heroItems.isEmpty { return }
        guard selection.mode != .off else {
            heroItems = []
            heroLoaded = selection
            return
        }
        heroTask = Task { [weak self] in await self?.loadHero(selection) }
    }

    /// What the banner shows: the mode, and the libraries left out of it (upstream #238).
    struct HeroSelection: Equatable {
        let mode: HomeHeroMode
        let excludedLibraries: Set<String>
        let mobile: Bool

        var cacheKey: String {
            FilterCacheKey.Home.hero(mode: mode.rawValue) + HomeHeroLibraries.signature(excludedLibraries)
                + (mobile ? ".mobile" : "")
        }
    }

    var currentHeroSelection: HeroSelection {
        let mode = surface == .mobileHome
            ? HomeHeroMode.storedForHome(scope: homeScope)
            : HomeHeroMode.stored(scope: homeScope)
        return HeroSelection(
            mode: mode,
            excludedLibraries: HomeHeroLibraries.excluded(scope: homeScope),
            mobile: surface == .mobileHome
        )
    }

    /// The banner's last titles per profile and mode, for this run of the app. Home is rebuilt
    /// when the profile or server changes and when a shell drops a tab page; without this the banner then came back empty, refetched and
    /// faded its art in again, while the rows beside it repainted at once from their feed cache.
    private static var heroMemory: [String: [JellyfinItem]] = [:]

    private func heroMemoryKey(_ selection: HeroSelection) -> String { "\(homeScope)|\(selection.cacheKey)" }

    /// Puts the remembered titles up before any request, the banner's half of `hydrateFeedFromCache`:
    /// this run's own first, else what the last run stored on disk. The disk copy is painted but not
    /// counted as loaded, so the request still goes out; that is what keeps random choices fresh on
    /// every launch, and a changed list then crossfades in rather than the banner popping in late and
    /// pushing the rows down.
    func recallHero(_ selection: HeroSelection? = nil) {
        let selection = selection ?? currentHeroSelection
        guard heroLoaded != selection, selection.mode != .off else { return }
        if let remembered = Self.heroMemory[heroMemoryKey(selection)] {
            heroItems = Self.heroMovies(remembered)
            heroLoaded = selection
        } else if heroItems.isEmpty,
                  let stored = FilterCache.shared.homeFilterItems(
                      filterKey: selection.cacheKey, identity: feedIdentity
                  ), !stored.isEmpty {
            heroItems = Self.heroMovies(stored)
        }
    }

    /// How many titles the carousel pages through.
    static let heroLimit = 8

    /// Movies across every source, keeping only the ones with a backdrop: a hero without
    /// art is a black slab. Its own query rather than a row's, because that row may be switched off
    /// and asks for none of the overview, genre and rating fields the hero prints. A source that
    /// fails just contributes nothing; the rows report reachability.
    ///
    /// Jellyfin cannot leave a library out of a query, only scope one to a single library. So a
    /// server with a library left out gets one query per library it still allows, and a server
    /// with none left out keeps the single unscoped query (upstream #238).
    func loadHero(_ selection: HeroSelection) async {
        let mode = selection.mode
        let query = Self.heroQuery(mode, mobile: selection.mobile)
        let excluded = selection.excludedLibraries
        // Secondaries are raced like every other fan-out, so a dead one cannot hold the banner for
        // the full request timeout (BRW-R202).
        let outcomes = await SourceFanOut.collect(sources, deadline: secondaryDeadline) { source in
            await Self.heroGroups(source: source, mode: mode, query: query, excluded: excluded)
                .map { group in group.map { $0.stamped(serverID: source.serverID) } }
        }
        let groups: [[[JellyfinItem]]] = outcomes.compactMap {
            if case .value(let items) = $0 { return items }
            return nil
        }
        guard !Task.isCancelled, selection == currentHeroSelection else { return }
        // A failed fetch has no groups. A successful empty answer has one empty group.
        // Keep only this selection's cached banner on failure, without overwriting its disk copy.
        if groups.allSatisfy(\.isEmpty) {
            if heroLoaded != selection {
                heroItems = []
                recallHero(selection)
            }
            if heroItems.isEmpty { heroLoaded = selection }
            return
        }
        let candidates = groups.joined().map { $0.filter { !($0.backdropImageTags ?? []).isEmpty } }
        let ordered = Self.orderHeroCandidates(candidates, mode: mode)
        let fresh = heroLoaded == selection && mode == .favorites
            ? Self.keepingPicks(heroItems, from: ordered, limit: Self.heroLimit)
            : Array(ordered.prefix(Self.heroLimit))
        // The same titles again leave the banner alone: a new array of the same pages would only
        // ask it to redraw what it already shows.
        if fresh.map(\.originKey) != heroItems.map(\.originKey) || heroLoaded != selection
            || (selection.mobile && fresh.map(\.localTrailerCount) != heroItems.map(\.localTrailerCount)) {
            heroItems = fresh
        }
        heroLoaded = selection
        Self.heroMemory[heroMemoryKey(selection)] = fresh
        // On the main actor, like the precompute's writes: eight items of JSON.
        FilterCache.shared.setHomeFilterItems(fresh, filterKey: selection.cacheKey, identity: feedIdentity)
    }

    static func orderHeroCandidates(_ groups: [[JellyfinItem]], mode: HomeHeroMode) -> [JellyfinItem] {
        let movies = groups.map(Self.heroMovies)
        return switch mode {
        // ISO 8601 strings sort chronologically as text.
        case .recentlyAdded: movies.joined().sorted { ($0.dateCreated ?? "") > ($1.dateCreated ?? "") }
        // Each server shuffled its own; shuffling again mixes the servers of a combined Home.
        case .discover, .favorites: movies.joined().shuffled()
        case .recommendations: HomeMerger.recommendations(movies, limit: heroLimit)
        case .topUnwatched:
            HomeMerger.merge(movies, type: .topRatedMovies, mergedContinueWatching: false, limit: heroLimit)
        case .randomMovie: movies.joined().randomElement().map { [$0] } ?? []
        case .off: []
        }
    }

    private static func heroMovies(_ items: [JellyfinItem]) -> [JellyfinItem] {
        items.filter { $0.type == .movie }
    }

    /// The titles already shown that are still candidates, in their order and with the fresh data,
    /// then new candidates in their given order up to `limit`. A removed favourite drops out.
    static func keepingPicks(_ shown: [JellyfinItem], from candidates: [JellyfinItem], limit: Int) -> [JellyfinItem] {
        let fresh = Dictionary(candidates.map { ($0.originKey, $0) }, uniquingKeysWith: { first, _ in first })
        var picks = shown.compactMap { fresh[$0.originKey] }
        var taken = Set(picks.map(\.originKey))
        for item in candidates where picks.count < limit && !taken.contains(item.originKey) {
            picks.append(item)
            taken.insert(item.originKey)
        }
        return Array(picks.prefix(limit))
    }

    /// One server's candidates. When its library list does not arrive, the server contributes
    /// nothing rather than an unscoped answer that would bring the left-out libraries back.
    nonisolated private static func heroGroups(
        source: HomeSource, mode: HomeHeroMode, query: ItemQuery, excluded: Set<String>
    ) async -> [[JellyfinItem]] {
        let service = source.libraryService
        let user = source.userID

        @Sendable func fetch(_ query: ItemQuery) async -> [[JellyfinItem]] {
            if mode == .recommendations {
                guard let limit = query.limit else { return [] }
                guard let recommendations = try? await service.getMovieRecommendations(
                    userID: user, parentID: query.parentID, limit: limit, fields: query.fields
                ) else { return [] }
                return recommendations.isEmpty ? [[]] : recommendations
            }
            guard let items = try? await service.getItems(userID: user, query: query).items else { return [] }
            return [items]
        }

        guard excluded.contains(where: { HomeHeroLibraries.key($0, belongsTo: source.serverID) }) else {
            return await fetch(query)
        }
        guard let libraries = try? await service.getLibraries(userID: user) else { return [] }
        let included = HomeHeroLibraries.included(libraries, serverID: source.serverID, excluded: excluded)
        guard !included.isEmpty else { return [[]] }
        return await withTaskGroup(of: [[JellyfinItem]].self) { group in
            for library in included {
                var scoped = query
                scoped.parentID = library.id
                group.addTask { await fetch(scoped) }
            }
            var all: [[JellyfinItem]] = []
            for await items in group { all += items }
            return all
        }
    }

    static func heroQuery(_ mode: HomeHeroMode, mobile: Bool = false) -> ItemQuery {
        var query = ItemQuery(
            includeItemTypes: [.movie],
            limit: mode == .randomMovie ? 1 : heroLimit * 2,
            fields: JellyfinEndpoint.homeRowFields + ",Overview,Genres,OfficialRating,ProductionYear"
        )
        if mobile { query.fields += ",LocalTrailerCount" }
        switch mode {
        case .recentlyAdded:
            query.sortBy = "DateCreated"
            query.sortOrder = "Descending"
            // This mode offers new films to watch. The Recently Added rows below keep everything.
            query.filters = ["IsUnplayed"]
        case .discover:
            query.sortBy = "Random"
            query.filters = ["IsUnplayed"]
        case .favorites:
            query.sortBy = "Random"
            query.isFavorite = true
        case .topUnwatched:
            query.sortBy = "CommunityRating"
            query.sortOrder = "Descending"
            query.filters = ["IsUnplayed"]
            query.imageTypes = [.backdrop]
            query.isVirtualItem = false
        case .randomMovie:
            query.sortBy = "Random"
            query.imageTypes = [.backdrop]
            query.isVirtualItem = false
        case .recommendations, .off:
            break
        }
        return query
    }

    func heroBackdropURL(for item: JellyfinItem) -> URL? {
        imageService.backdropURL(for: item, maxWidth: ImageWidth.fullBleed)
    }

    /// The upright iPhone's banner crops the backdrop to 4:5 (see `ImageWidth.tallHero`).
    func heroTallBackdropURL(for item: JellyfinItem) -> URL? {
        imageService.backdropURL(for: item, maxWidth: ImageWidth.tallHero)
    }

    /// The upright iPhone's banner falls back to the poster for a title without a backdrop. 1280 covers the widest iPhone at 3x (440pt is 1320px, cropped at the sides by the 4:5
    /// box); `fullBleed` decoded a 2:3 poster at 1920x2880, 22MB per page, and slowed every swipe.
    func heroPosterURL(for item: JellyfinItem) -> URL? {
        imageService.posterURL(for: item, maxWidth: 1280)
    }
}
