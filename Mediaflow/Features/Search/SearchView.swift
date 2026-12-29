import SwiftUI

struct SearchResultsTabs: View {
    let selection: SearchResultsTab
    let select: (SearchResultsTab) -> Void

    var body: some View {
        HStack(spacing: 8) {
            ForEach(SearchResultsTab.allCases, id: \.self) { tab in
                let selected = tab == selection
                let title: LocalizedStringKey = tab == .library ? "search.results.library" : "search.results.requests"
                Button {
                    select(tab)
                } label: {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(SearchResultsTabStyle(isSelected: selected))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("search.results.tab.\(tab.rawValue)")
            }
        }
        #if os(tvOS)
        .frame(maxWidth: 700)
        .focusSection()
        #else
        .frame(maxWidth: 420)
        #endif
    }
}

private struct SearchResultsTabStyle: ButtonStyle {
    let isSelected: Bool
    @Environment(\.appearanceTheme) private var appearanceTheme
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        let isFilled = isSelected || configuration.isPressed
        let palette = appearanceTheme.palette
        return configuration.label
            .foregroundStyle(isFilled ? palette.foreground.color : .primary)
            .background(isFilled ? palette.control.color : Color.primary.opacity(0.10), in: .capsule)
            .contentShape(.capsule)
            .focusStroke(Capsule(), isFocused: isFocused && !isSelected)
            .focusResponse(.tile, isFocused: isFocused)
    }
}

#if os(iOS) || os(tvOS)
enum MobileSearchLibrarySection {
    case unwatched, newReleases, genre(JellyfinGenre)

    var id: String {
        switch self {
        case .unwatched: "search-watch-next"
        case .newReleases: "search-new-releases"
        case .genre(let genre): "search-genre-\(genre.id)"
        }
    }

    var title: String {
        switch self {
        case .unwatched: String(localized: "search.mobile.watchNext")
        case .newReleases: String(localized: "search.mobile.newReleases")
        case .genre(let genre): genre.name
        }
    }

    var sort: LibrarySort {
        switch self {
        case .unwatched: LibrarySort(key: .rating, descending: true)
        case .newReleases: LibrarySort(key: .releaseDate, descending: true)
        case .genre: .default
        }
    }

    func sortScope(profile: ProfileKey?) -> LibrarySortScope? {
        guard case .genre(let genre) = self, let profile else { return nil }
        return .genre(name: genre.name, scope: profile.storageScope)
    }

    func query(limit: Int, includesDescription: Bool = false) -> ItemQuery {
        let fields = JellyfinEndpoint.homeRowFields + (includesDescription ? ",Overview,Genres" : "")
        var query = ItemQuery(includeItemTypes: [.movie, .series], limit: limit, fields: fields)
        switch self {
        case .unwatched:
            query.includeItemTypes = [.movie]
            query.filters = ["IsUnplayed"]
        case .newReleases:
            query.maxPremiereDate = .now
        case .genre(let genre):
            genre.apply(to: &query, useIDs: true)
        }
        return sort.applied(to: query)
    }

    func destination(profile: ProfileKey?, usesLibraryFilters: Bool = false) -> some View {
        #if os(iOS)
        let showsMediaList = switch self {
        case .unwatched: true
        default: false
        }
        #endif
        let cacheScope: FilterCacheScope?
        let isGenre: Bool
        if case .genre = self { isGenre = true } else { isGenre = false }
        if case .genre(let genre) = self, let profile {
            cacheScope = FilterCacheScope(key: FilterCacheKey.Home.genre(name: genre.name),
                                          identity: CacheIdentity(serverID: profile.serverID, userID: profile.userID))
        } else {
            cacheScope = nil
        }
        #if os(tvOS)
        return FilteredGridView(title: title, query: query(limit: 50), cacheScope: cacheScope,
                                sortScope: sortScope(profile: profile), usesLibraryFilters: usesLibraryFilters && isGenre,
                                initialSort: sort,
                                usesBackdropFallback: isGenre)
        #else
        return FilteredGridView(title: title, query: query(limit: 50), cacheScope: cacheScope, sortScope: sortScope(profile: profile),
                                usesLibraryFilters: usesLibraryFilters && isGenre,
                                usesMobileBrowseStyle: true, initialSort: sort, showsMobileMediaList: showsMediaList,
                                usesBackdropFallback: isGenre)
        #endif
    }
}
#endif

/// The three platform layouts provide their existing grid and cast cards.
/// A section keeps its identity when a late person match moves it above the grid.
struct SearchResultsContent<Titles: View, People: View>: View {
    let sections: SearchSections
    let onSelectProvider: (CatalogProvider, Bool) -> Void
    @ViewBuilder let titles: () -> Titles
    @ViewBuilder let people: () -> People

    var body: some View {
        ForEach(sections.order, id: \.self) { section in
            switch section {
            case .titles: titles()
            case .people: people()
            case .studios, .services:
                let isStudio = section == .studios
                SearchProviderRow(providers: isStudio ? sections.studios : sections.services,
                                  isStudio: isStudio, onSelect: { onSelectProvider($0, isStudio) })
            }
        }
    }
}

private struct SearchProviderRow: View {
    let providers: [CatalogProvider]
    let isStudio: Bool
    let onSelect: (CatalogProvider) -> Void
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @State private var artwork: Artwork?

    private struct Lookup: Equatable, Sendable {
        let identity: CacheIdentity?
        let keys: [Int: String]
    }

    private struct Artwork: Sendable {
        let lookup: Lookup
        let paths: [Int: String]
    }

    var body: some View {
        let enabled = SeerrSurfacePolicy.browsingEnabled(appState: appState, appearance: dependencies.appearancePreferences)
        let urls: SeerrImageURL = enabled ? dependencies.seerrImageURLs : .unavailable
        let keys = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, $0.catalogFilter(isStudio: isStudio).cacheKey) })
        let lookup = Lookup(identity: enabled ? appState.cacheIdentity : nil, keys: keys)
        let paths = artwork?.lookup == lookup ? artwork?.paths : nil
        CatalogProviderRow(
            titleKey: isStudio ? "catalog.section.studios" : "home.discoverProviders",
            providers: providers,
            onSelect: onSelect,
            backdropFor: { urls.backdrop(path: paths?[$0.id], size: .w780) },
            usesPortraitArtwork: !isStudio,
            imageURLs: urls
        )
        .task(id: lookup) {
            let result = await Self.cachedArtwork(lookup)
            if !Task.isCancelled { artwork = result }
        }
    }

    /// Logos render immediately. Read only the matching catalog pages, off the UI thread.
    @concurrent private static func cachedArtwork(_ lookup: Lookup) async -> Artwork? {
        guard let identity = lookup.identity else { return nil }
        var paths: [Int: String] = [:]
        for (id, key) in lookup.keys {
            guard !Task.isCancelled else { return nil }
            let page = FilterCache.shared.catalogPage(filterKey: key, identity: identity)
            paths[id] = page?.items.first(where: { $0.backdropPath != nil })?.backdropPath
        }
        return Artwork(lookup: lookup, paths: paths)
    }
}

struct SearchView: View {
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    @Environment(\.shellBarInset) private var shellBarInset
    @Environment(\.shellPageFocusRequest) private var pageFocusRequest
    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }
    /// The edge the section headings and their rows share with every other tab (upstream #140).
    private var leadingInset: CGFloat { metrics.rowLeading(shellPaysLeading: shellPaysLeading) }
    @State private var viewModel: SearchViewModel?
    @State private var prefetchTask: Task<Void, Never>?
    @State private var destination: Destination?
    /// Drives the iOS bar's Cancel button: the keyboard covers the tab bar, so without it Return was
    /// the only way out of the field (upstream #208).
    @State private var isSearchFieldEditing = false
    #if os(tvOS)
    @Environment(\.shellPageIsShown) private var pageIsShown
    @Environment(\.scenePhase) private var scenePhase
    @State private var televisionShelves: TelevisionShelves?
    @State private var isLoadingShelves = true
    @State private var televisionPopularity: TelevisionPopularity?
    @State private var selectedPopularity = Popularity.movies
    @State private var televisionPremieres: MobileSearchPremiere.Feed?
    @State private var loadedPremieres: PremiereIdentity?

    private enum Popularity: String, Hashable, CaseIterable {
        case movies, shows

        var type: ItemType { self == .movies ? .movie : .series }
        var title: LocalizedStringKey { self == .movies ? "search.mobile.movies" : "search.mobile.shows" }
        var subtitle: LocalizedStringKey {
            self == .movies ? "search.mobile.popular.subtitle" : "search.mobile.popular.seriesSubtitle"
        }
    }

    private struct TelevisionPopularity {
        let profile: ProfileKey
        let loadedAt: Date
        let items: [JellyfinItem]?
        var unavailableMessage: LocalizedStringKey? = nil
    }

    private struct PremiereIdentity: Equatable {
        let profile: ProfileKey
        let serverID: String
        let userID: Int?
    }

    private struct TelevisionShelves: Sendable {
        let profile: ProfileKey
        var loadedAt: Date?
        var watchNext: FilterCache.SearchShelfEntry?
        var newReleases: [JellyfinItem] = []
        var genres: [JellyfinGenre] = []
    }

    private var televisionShelfProfile: ProfileKey? {
        pageIsShown && destination == nil && scenePhase == .active ? appState.profileKey : nil
    }

    private var currentPopularity: TelevisionPopularity? {
        televisionPopularity?.profile == appState.profileKey ? televisionPopularity : nil
    }

    private var premiereIdentity: PremiereIdentity? {
        guard seerrBrowsingEnabled, let profile = appState.profileKey,
              let serverID = appState.activeSeerrServer?.id else { return nil }
        return PremiereIdentity(profile: profile, serverID: serverID, userID: appState.activeSeerrUser?.id)
    }

    private var visiblePremieres: MobileSearchPremiere.Feed? {
        guard let premiereIdentity, loadedPremieres == premiereIdentity else { return nil }
        return televisionPremieres
    }
    #endif

    private var seerrBrowsingEnabled: Bool {
        SeerrSurfacePolicy.browsingEnabled(
            appState: appState,
            appearance: dependencies.appearancePreferences
        )
    }

    /// One cover for all three result kinds. Stacking a `fullScreenCover` per kind is the shape
    /// where only the last one attached ever presents, and the older path dies without a warning.
    private enum Destination: Identifiable {
        case library(JellyfinItem)
        /// A result's Play: its detail page, straight into the player.
        case play(JellyfinItem, fromBeginning: Bool)
        case catalog(SeerrMedia)
        case provider(CatalogProvider, isStudio: Bool)
        case person(PersonRoute)
        #if os(iOS) || os(tvOS)
        case librarySection(MobileSearchLibrarySection)
        #endif
        #if os(tvOS)
        case popularity(Popularity), premieres, genres
        #endif

        var id: String {
            switch self {
            case .library(let item): "library-\(item.id)"
            case .play(let item, let fromBeginning): "play-\(item.id)-\(fromBeginning)"
            case .catalog(let media): "catalog-\(media.stableKey)"
            case .provider(let provider, let isStudio): provider.catalogFilter(isStudio: isStudio).id
            case .person(let route): "person-\(route.id)"
            #if os(iOS) || os(tvOS)
            case .librarySection(let section): section.id
            #endif
            #if os(tvOS)
            case .popularity(let kind): "popular-\(kind.rawValue)"
            case .premieres: "premieres"
            case .genres: "all-genres"
            #endif
            }
        }
    }

    var body: some View {
        ThemeNavigationStack {
            VStack(spacing: 0) {
                #if os(tvOS)
                // SwiftUI's own search, not a UISearchContainerViewController in a representable: on
                // tvOS 26 the system keyboard cannot move inside a SwiftUI host. Its keys move through
                // focus guides of their own, and the host leaves layout guides out of what it hands
                // the focus engine, so every press failed and focus stayed on the first key, with the
                // linear and the grid layout alike (measured in the tvOS 26.5 simulator, also with a
                // bare container in a UIHostingController; tvOS 27 fixed it). `.searchable` is not
                // affected on either version.
                if let vm = viewModel {
                    resultsArea(vm: vm)
                        .searchable(
                            text: Bindable(vm).query,
                            prompt: Text("search.mobile.prompt")
                        )
                        .autocorrectionDisabled()
                        .focusSection()
                        .onChange(of: vm.query) { _, _ in
                            vm.scheduleSearch()
                        }
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                #elseif os(iOS)
                if let vm = viewModel {
                    MobileSearchPage(viewModel: vm, isEditing: $isSearchFieldEditing,
                                     makeCastMember: { personMember($0) },
                                     onSelectLibrary: { destination = .library($0) },
                                     onSelectCatalog: { destination = .catalog($0) },
                                     onSelectPerson: { destination = .person($0) },
                                     onSelectProvider: { destination = .provider($0, isStudio: $1) },
                                     onOpenLibrarySection: { destination = .librarySection($0) })
                        .id(appState.profileKey)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                #else
                searchBar

                if let vm = viewModel {
                    resultsArea(vm: vm)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                #endif
            }
            .reservesShellChrome()
            // Below the cover, so a detail page's own rows do not ask this host for a second one.
            .environment(\.playMediaItem, PlayMediaItemAction { item, fromBeginning in
                destination = .play(item, fromBeginning: fromBeginning)
            })
            // Full-screen cover (over the tab bar) instead of a push: the bar is never hidden/removed, so it is never re-templated gray on return (tvOS 26). See detailCover.
            .detailCover(item: $destination) { destination in
                switch destination {
                case .library(let item):
                    DetailRouterView(item: item)
                case .play(let item, let fromBeginning):
                    DetailRouterView(item: item, autoPlay: true, autoPlayFromBeginning: fromBeginning)
                case .catalog(let media):
                    #if os(tvOS)
                    CatalogDetailView(media: media, opensLibraryDetail: true)
                    #else
                    CatalogDetailView(media: media)
                    #endif
                case .provider(let provider, let isStudio):
                    if seerrBrowsingEnabled {
                        CatalogFilteredGridView(filter: provider.catalogFilter(isStudio: isStudio),
                                                cacheIdentity: appState.cacheIdentity)
                    } else {
                        FilteredGridView(
                            title: provider.name,
                            query: ItemQuery(includeItemTypes: [.movie, .series], sortBy: "SortName",
                                             sortOrder: "Ascending", limit: 50, studioNames: provider.jellyfinStudioNames,
                                             fields: JellyfinEndpoint.homeRowFields)
                        )
                    }
                case .person(let route):
                    PersonDetailView(route: route)
                #if os(iOS) || os(tvOS)
                case .librarySection(let section):
                    section.destination(profile: appState.profileKey, usesLibraryFilters: true)
                #endif
                #if os(tvOS)
                case .popularity(let kind):
                    MobileJellyfinShelfPage(title: Text("search.mobile.popular"),
                                            items: popularityItems(kind), style: .poster, imageURL: televisionPoster)
                case .premieres:
                    MobileSearchPremieresPage(currentFeed: { visiblePremieres }, columnCount: 2)
                case .genres:
                    if let profile = appState.profileKey, let shelves = televisionShelves, shelves.profile == profile {
                        MobileSearchGenresPage(genres: shelves.genres, profile: profile)
                    }
                #endif
                }
            }
        }
        #if os(tvOS)
        // The bar's room as real padding, so the search starts below it. A safe-area inset outside
        // the stack never reaches the UIKit search, and the one ThemeNavigationStack gives its root
        // would only push the results down, so it is zeroed here.
        .environment(\.shellBarInset, 0)
        .padding(.top, shellBarInset)
        .tint(.primary)
        .task(id: televisionShelfProfile) {
            if let profile = televisionShelfProfile { await loadTelevisionShelves(profile) }
        }
        .task(id: televisionShelfProfile) {
            if let profile = televisionShelfProfile { await loadTelevisionPopularity(profile) }
        }
        .task(id: televisionShelfProfile != nil ? premiereIdentity : nil) {
            if televisionShelfProfile != nil, let identity = premiereIdentity {
                await loadTelevisionPremieres(identity)
            }
        }
        #endif
        .onAppear {
            bootstrap()
            #if !os(tvOS)
            if let search = appState.spotlightSearch, appState.widgetTabRoots[.search] == search.id,
               let vm = viewModel, dependencies.spotlightProfile == search.profile {
                appState.spotlightSearch = nil
                vm.query = search.query
                vm.scheduleSearch()
            }
            #endif
        }
        #if os(iOS)
        .onChange(of: appState.requestSearchFieldFocus) { _, _ in
            isSearchFieldEditing = true
        }
        #endif
        // A running search must not publish titles from a server that just left.
        .onChange(of: dependencies.sessionRegistry.participantsRevision) { _, _ in
            guard let vm = viewModel, let userID = appState.activeUser?.id else { return }
            vm.sources = dependencies.searchSources(activeUserID: userID)
            if !vm.query.isEmpty { vm.scheduleSearch() }
        }
        // Reactive Seerr hookup: bootstrap captures the flag once, so hitting Search before restoreSession finishes the Seerr part would pin a nil service for the session. Re-sync on change keeps the catalog half live, and it follows the Catalog tab's visibility too (upstream #62).
        .onChange(of: seerrBrowsingEnabled) { _, enabled in
            viewModel?.seerrSearchService = enabled ? dependencies.seerrSearchService : nil
            // Re-run the active query so the Seerr half catches up without retyping.
            viewModel?.scheduleSearch()
        }
        .onReceive(NotificationCenter.default.publisher(for: .seerrRequestsDidChange)) { _ in
            if seerrBrowsingEnabled { viewModel?.scheduleSearch() }
        }
        .onChange(of: appState.profileKey) { _, newValue in
            // Profile switch: drop the VM so .onAppear rebuilds for the new user (mirrors HomeView); keeping it pins the old userID into /Users/{id}/Items searches, 403ing the new token.
            destination = nil
            prefetchTask?.cancel()
            viewModel = nil
            guard newValue != nil else { return }
            bootstrap()
        }
        // Pre-warm the poster cache on results-change so first focus doesn't pay round-trip + decode. Bounded-concurrency prefetch so it doesn't starve foreground bandwidth.
        // One handler on a combined key: a search sets all three lists in one pass, and three
        // handlers started three prefetches of the same URLs (BRW-203).
        .onChange(of: searchPosterKey) { _, _ in
            prefetchSearchPosters()
        }
        .onChange(of: dependencies.seerrImageURLs) { _, _ in
            prefetchSearchPosters()
        }
    }

    private var searchPosterKey: [String] {
        guard let vm = viewModel else { return [] }
        return vm.jellyfinResults.map(\.originKey) + vm.seerrResults.map(\.stableKey) + vm.peopleResults.map { "p\($0.id)" }
    }

    /// Hand current result poster URLs to `ImageCache.prefetch`; cached URLs are skipped, so only new posters pay network on each results-change.
    private func prefetchSearchPosters() {
        guard let vm = viewModel else { return }
        let seerrImageURLs = dependencies.seerrImageURLs
        var urls: [URL] = []
        for item in vm.jellyfinResults {
            if let url = dependencies.jellyfinImageService.posterURL(for: item) {
                urls.append(url)
            }
        }
        for media in vm.seerrResults {
            if let url = seerrImageURLs.poster(
                path: media.posterPath, size: .covering(ImageWidth.card)
            ) {
                urls.append(url)
            }
        }
        for person in vm.peopleResults {
            if let url = personPortraitURL(person.portrait) {
                urls.append(url)
            }
        }
        // The cancelled run releases its URL claims as it drains; waiting for it keeps the
        // replacement from skipping them (audit review R-BROWSE-1).
        let previous = prefetchTask
        previous?.cancel()
        guard !urls.isEmpty else { return }
        let auth = ImageAuth.snapshot(dependencies.sessionRegistry)
        prefetchTask = Task.detached(priority: .utility) {
            await previous?.value
            await ImageCache.prefetch(urls, auth: auth)
        }
    }

    #if os(macOS)
    @ViewBuilder
    private var searchBar: some View {
        if let vm = viewModel {
            HStack(spacing: 14) {
                HStack(spacing: 14) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    searchField(vm: vm)
                        .frame(maxWidth: .infinity, maxHeight: 42)
                        .onChange(of: vm.query) { _, _ in
                            vm.scheduleSearch()
                        }

                    if vm.isSearching {
                        ProgressView()
                            .scaleEffect(0.8)
                    }
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.Theme.restFill)
                )

            }
            .padding(.leading, metrics.screenLeading(shellPaysLeading: shellPaysLeading))
            .padding(.trailing, metrics.screenHInset)
            .padding(.top, 38)
            .padding(.bottom, 18)
        }
    }

    @ViewBuilder
    private func searchField(vm: SearchViewModel) -> some View {
        let placeholder = String(localized: "search.placeholder", defaultValue: "Search")
        SearchTextField(text: Bindable(vm).query, placeholder: placeholder)
    }
    #endif

    @ViewBuilder
    private func resultsArea(vm: SearchViewModel) -> some View {
        #if os(tvOS)
        let query = vm.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let shelves = televisionShelves?.profile == appState.profileKey ? televisionShelves : nil
        let genres = query.count >= 2 ? shelves?.genres.filter { $0.matchesSearch(query) } ?? [] : []
        let library = televisionLibraryMatches(vm.jellyfinResults, query: query, shelves: shelves)
        let catalog = seerrBrowsingEnabled ? SeerrLibraryDedupe.removing(vm.seerrResults, matching: library) : []
        // One scroll view for hits and empty states alike. Once the results host shows a scroll view,
        // UISearchController moves the field and keys into a container that scrolls with it, and when
        // the scroll view goes away again it lays the field out from the top of the screen, ignoring
        // the safe area: the field slid behind the top bar and the line above the keys (measured on an
        // Apple TV: field at y=0 instead of 157 after the hits gave way to an empty state).
        ScrollView(.vertical, showsIndicators: false) {
            Text("tab.search")
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("search.heading")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, leadingInset)
                .padding(.trailing, metrics.rowInset)
                .padding(.vertical, 8)

            if query.isEmpty, let profile = appState.profileKey {
                televisionDiscovery(shelves, profile: profile)
            } else if query.count == 1 {
                ContentUnavailableView("search.mobile.enterMore", systemImage: "magnifyingglass")
                    .containerRelativeFrame(.vertical)
            } else {
                televisionResults(vm: vm, library: library, catalog: catalog, genres: genres)
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .drivesShellBar()
        .background(SearchKeyboardFocuser(request: pageFocusRequest))
        #else
        if vm.query.trimmingCharacters(in: .whitespacesAndNewlines).count < 2 {
            emptyState(vm: vm)
        } else {
            resultsView(vm: vm)
        }
        #endif
    }

    #if os(tvOS)
    private func televisionLibraryMatches(_ results: [JellyfinItem], query: String,
                                          shelves: TelevisionShelves?) -> [JellyfinItem] {
        guard query.count >= 2, let shelves else { return results }
        var seen = Set(results.map(\.originKey))
        let additional = ((shelves.watchNext?.items ?? []) + shelves.newReleases).filter { item in
            let matches = item.overview?.localizedStandardContains(query) == true
                || item.genres?.contains(where: { $0.localizedStandardContains(query) }) == true
                || item.displayGenres.contains { $0.localizedStandardContains(query) }
            return matches && seen.insert(item.originKey).inserted
        }
        return results + additional
    }

    private func televisionDiscovery(_ shelves: TelevisionShelves?, profile: ProfileKey) -> some View {
        let suggestions = shelves?.watchNext?.items ?? []
        return LazyVStack(alignment: .leading, spacing: 32) {
            if !suggestions.isEmpty || isLoadingShelves && shelves?.watchNext == nil {
                televisionSuggestions(suggestions)
            }
            televisionPopularityShelf
            if let visiblePremieres, visiblePremieres.showsShelf {
                MobileSearchPremieresShelf(
                    premieres: visiblePremieres.preview, columnCount: 2, onOpenSection: { destination = .premieres },
                    onSelect: { premiere in
                        switch premiere.source {
                        case .movie(let media): destination = .catalog(media)
                        case .episode(_, let series): destination = .library(series)
                        }
                    }
                )
            }
            if let items = shelves?.newReleases, !items.isEmpty {
                televisionShelf(.newReleases, items: items, subtitle: "search.mobile.newReleases.subtitle")
            }
            if let genres = shelves?.genres, !genres.isEmpty {
                MobileSearchGenreShelf(
                    genres: genres, profile: profile, onOpenSection: { destination = .genres },
                    onSelect: { destination = .librarySection(.genre($0)) }
                )
            }
            if !isLoadingShelves, let popularity = currentPopularity, popularity.items?.isEmpty != false,
               suggestions.isEmpty, shelves?.genres.isEmpty != false, shelves?.newReleases.isEmpty != false,
               visiblePremieres?.showsShelf != true, premiereIdentity == nil || visiblePremieres != nil {
                if shelves?.loadedAt == nil && shelves?.watchNext == nil {
                    ContentUnavailableView {
                        Label("tab.search", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text("search.error.connection")
                    } actions: {
                        Button("home.retry") { Task { await retryDiscovery(profile) } }
                            .buttonStyle(.glass)
                            .tint(.primary)
                    }
                } else {
                    ContentUnavailableView("search.mobile.discovery.empty", systemImage: "film.stack")
                }
            }
        }
        .padding(.vertical, 22)
    }

    private func popularityItems(_ kind: Popularity) -> [JellyfinItem] {
        currentPopularity?.items?.filter { $0.type == kind.type } ?? []
    }

    private var televisionPopularityShelf: some View {
        let feed = currentPopularity
        let items = popularityItems(selectedPopularity)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                MediaRowHeading(
                    title: Text("search.mobile.popular"), subtitle: selectedPopularity.subtitle,
                    action: items.count > MobileBrowse.rankedPreviewLimit
                        ? { destination = .popularity(selectedPopularity) } : nil
                )
                Spacer(minLength: 20)
                if feed == nil || feed?.items != nil {
                    Menu {
                        ForEach(Popularity.allCases, id: \.self) { kind in
                            Button {
                                selectedPopularity = kind
                            } label: {
                                if kind == selectedPopularity {
                                    Label(kind.title, systemImage: "checkmark")
                                } else {
                                    Text(kind.title)
                                }
                            }
                        }
                    } label: {
                        Label(selectedPopularity.title, systemImage: "chevron.down")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    .menuOrder(.fixed)
                    .disabled(feed == nil)
                }
            }
            .padding(.leading, leadingInset)
            .padding(.trailing, metrics.rowInset)
            .focusSection()

            if let feed, items.isEmpty {
                Text(feed.unavailableMessage ?? "search.mobile.popular.empty")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.leading, leadingInset)
                    .padding(.trailing, metrics.rowInset)
            } else {
                MobileRankedPosterRow(isShown: pageIsShown && destination == nil) { width, animated in
                    if feed == nil {
                        ForEach(1...3, id: \.self) { rank in
                            MobileRankedPosterPlaceholder(rank: rank, width: width)
                        }
                    }
                    ForEach(Array(items.prefix(MobileBrowse.rankedPreviewLimit).enumerated()), id: \.element.originKey) { index, item in
                        MobileRankedPosterCard(rank: index + 1, title: item.name, width: width, animated: animated,
                                               opensMenuOnHold: true,
                                               onSelect: { destination = .library(item) }) {
                            MediaCard(item: item, imageURL: televisionPoster(item), presentation: .artworkOnly,
                                      artworkSize: CGSize(width: width, height: width * 1.5))
                        }
                        .mediaContextMenu(for: item) { destination = .library($0) }
                    }
                }
                .id(selectedPopularity)
                .focusSectionCompat()
            }
        }
    }

    private func televisionSuggestions(_ items: [JellyfinItem]) -> some View {
        let posterWidth = metrics.posterSize.width * 2.05
        let posterSize = CGSize(width: posterWidth, height: posterWidth * 1.5)
        return VStack(alignment: .leading, spacing: 12) {
            MediaRowHeading(
                title: Text(MobileSearchLibrarySection.unwatched.title),
                subtitle: "search.mobile.watchNext.subtitle",
                action: items.isEmpty ? nil : { destination = .librarySection(.unwatched) }
            )
            .padding(.leading, leadingInset)
            .padding(.trailing, metrics.rowInset)

            RowScrollView(leading: leadingInset, trailing: metrics.rowInset, vertical: metrics.rowVerticalPadding) {
                LazyHStack(spacing: metrics.itemSpacing) {
                    if items.isEmpty {
                        ForEach(0..<3, id: \.self) { _ in
                            MobileLoadingArtwork()
                                .frame(width: posterSize.width, height: posterSize.height)
                                .clipShape(.rect(cornerRadius: ArtworkCorner.radius))
                        }
                    }
                    ForEach(items.prefix(MobileBrowse.rankedPreviewLimit), id: \.originKey) { item in
                        let open = { destination = .library(item) }
                        FocusableCard(opensMenuOnHold: true, action: open, exposesButtonSemantics: true) { isFocused in
                            MediaCard(
                                item: item,
                                imageURL: dependencies.jellyfinImageService.posterURL(
                                    for: item, maxWidth: Int((posterSize.width * metrics.screenScale).rounded(.up))
                                ),
                                isFocused: isFocused, presentation: .artworkOnly, artworkSize: posterSize
                            )
                            .overlay(alignment: .bottom) {
                                televisionSuggestionCaption(item)
                                    .accessibilityHidden(true)
                            }
                        }
                        .accessibilityLabel(Text(verbatim: item.name))
                        .mediaContextMenu(for: item) { destination = .library($0) }
                    }
                }
            }
            .focusSectionCompat()
        }
    }

    private func televisionSuggestionCaption(_ item: JellyfinItem) -> some View {
        let metadata = [item.productionYear.map(String.init), item.displayGenres.first,
                        item.runTimeTicks.map(\.ticksToDurationDisplay)].compactMap { $0 }.joined(separator: " · ")
        return VStack(spacing: 8) {
            Text(verbatim: item.name).font(.title3.bold()).lineLimit(2)
            if !metadata.isEmpty { Text(verbatim: metadata).font(.caption) }
            if let overview = item.overview, !overview.isEmpty {
                Text(verbatim: overview).font(.caption).foregroundStyle(.white.opacity(0.82)).lineLimit(2)
            }
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 22)
        .padding(.top, 70)
        .padding(.bottom, 30)
        .frame(maxWidth: .infinity)
        .background(.linearGradient(colors: [.clear, .black.opacity(0.95)], startPoint: .top, endPoint: .bottom))
        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 16, bottomTrailingRadius: 16))
    }

    private func televisionShelf(_ section: MobileSearchLibrarySection, items: [JellyfinItem],
                                 subtitle: LocalizedStringKey) -> some View {
        HorizontalMediaRow(
            title: LocalizedStringKey(section.title), items: items,
            imageURLProvider: { dependencies.jellyfinImageService.posterURL(for: $0) },
            onItemSelected: { destination = .library($0) }, cardStyle: .poster,
            presentation: .artworkOnly, subtitle: subtitle,
            onOpenSection: { destination = .librarySection(section) }
        )
    }

    private func televisionPoster(_ item: JellyfinItem) -> URL? {
        dependencies.jellyfinImageService.posterURL(for: item)
    }

    private func televisionResults(vm: SearchViewModel, library: [JellyfinItem], catalog: [SeerrMedia],
                                   genres: [JellyfinGenre]) -> some View {
        let width = metrics.posterSize.width * dependencies.appearancePreferences.cardScale
        let size = CGSize(width: width, height: width * 1.5)
        let columns = [GridItem(.adaptive(minimum: width, maximum: width), spacing: metrics.itemSpacing, alignment: .top)]
        let tab = vm.resultsTab(hasLibrary: !library.isEmpty, hasRequests: !catalog.isEmpty,
                                offersRequests: seerrBrowsingEnabled)
        let libraryHits = tab == .library ? library : []
        let requestHits = tab == .requests ? catalog : []
        let genreHits = tab == .library ? genres : []
        return LazyVStack(alignment: .leading, spacing: 20) {
            if seerrBrowsingEnabled {
                SearchResultsTabs(selection: tab) { vm.selectedResultsTab = $0 }
                    .padding(.leading, leadingInset)
                    .padding(.trailing, metrics.rowInset)
            }
            SearchResultsContent(sections: vm.sections, onSelectProvider: {
                destination = .provider($0, isStudio: $1)
            }) {
                if !genreHits.isEmpty {
                    RowScrollView(leading: leadingInset, trailing: metrics.rowInset, vertical: metrics.rowVerticalPadding) {
                        HStack(spacing: 16) {
                            ForEach(genreHits) { genre in
                                Button { destination = .librarySection(.genre(genre)) } label: {
                                    Text(verbatim: genre.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                }
                                .buttonStyle(.glass)
                            }
                        }
                    }
                    .focusSectionCompat()
                }

                if !libraryHits.isEmpty || !requestHits.isEmpty {
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 26) {
                        ForEach(libraryHits, id: \.originKey) { item in
                            televisionResultCard(title: item.name, opensMenuOnHold: true,
                                                 action: { destination = .library(item) }) { isFocused in
                                MediaCard(item: item, imageURL: televisionPoster(item), isFocused: isFocused,
                                          presentation: .artworkOnly, artworkSize: size)
                            }
                            .mediaContextMenu(for: item) { destination = .library($0) }
                        }
                        ForEach(requestHits, id: \.stableKey) { media in
                            let status = media.mediaInfo?.displayStatus ?? .unknown
                            televisionResultCard(title: media.displayTitle, action: { destination = .catalog(media) }) { isFocused in
                                SeerrMediaCard(media: media, isFocused: isFocused,
                                               presentation: .artworkWithBadges, artworkWidth: width)
                            }
                            .accessibilityValue(Text(LocalizedStringKey(status.localizationKey)), isEnabled: status != .unknown)
                        }
                    }
                    .padding(.leading, leadingInset)
                    .padding(.trailing, metrics.rowInset)
                    .focusSectionCompat()
                } else if vm.isSearching || !vm.sections.hasOtherResults && genreHits.isEmpty {
                    emptyState(vm: vm)
                        .frame(minHeight: 180)
                }
            } people: {
                MediaCastRow(title: "search.section.people", members: vm.peopleResults.map { personMember($0) },
                             inset: leadingInset) { member in
                    destination = .person(PersonRoute(member: member))
                }
            }

        }
        .padding(.vertical, 22)
    }

    private func televisionResultCard<Artwork: View>(title: String, opensMenuOnHold: Bool = false,
                                                      action: @escaping () -> Void,
                                                      @ViewBuilder artwork: @escaping (Bool) -> Artwork) -> some View {
        FocusableCard(opensMenuOnHold: opensMenuOnHold, action: action, exposesButtonSemantics: true) { isFocused in
            VStack(alignment: .leading, spacing: 8) {
                artwork(isFocused)
                Text(verbatim: title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityLabel(Text(verbatim: title))
    }

    private func retryDiscovery(_ profile: ProfileKey) async {
        guard televisionShelfProfile == profile, !isLoadingShelves else { return }
        async let library: Void = loadTelevisionShelves(profile, force: true)
        async let monthly: Void = loadTelevisionPopularity(profile, force: true)
        if let identity = premiereIdentity { await loadTelevisionPremieres(identity) }
        _ = await (library, monthly)
    }

    private func loadTelevisionShelves(_ profile: ProfileKey, force: Bool = false) async {
        let identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
        let library = dependencies.jellyfinLibraryService
        let client = dependencies.jellyfinClient
        let token = client.accessToken
        func sessionIsCurrent() -> Bool {
            !Task.isCancelled && televisionShelfProfile == profile && client.accessToken == token
        }

        guard sessionIsCurrent() else { return }
        isLoadingShelves = true
        defer { if sessionIsCurrent() { isLoadingShelves = false } }

        var shelves: TelevisionShelves
        if let previous = televisionShelves, previous.profile == profile {
            shelves = previous
            if !force, let loaded = previous.loadedAt, Date.now.timeIntervalSince(loaded) < 300,
               previous.watchNext?.isFresh(for: .watchNext) == true { return }
        } else {
            // Paint both cached rows before waiting for a slow or unavailable server.
            shelves = await Self.cachedShelves(identity: identity, profile: profile)
            guard sessionIsCurrent() else { return }
            televisionShelves = shelves
        }

        async let genres = try? library.getGenreCatalogSource(userID: profile.userID)
        async let recent = try? library.getItems(userID: profile.userID,
            query: MobileSearchLibrarySection.newReleases.query(limit: MobileBrowse.posterPreviewLimit,
                                                                includesDescription: true)).items
        if force || shelves.watchNext?.isFresh(for: .watchNext) != true {
            let query = MobileSearchLibrarySection.unwatched.query(limit: MobileBrowse.rankedPreviewLimit,
                                                                   includesDescription: true)
            let items = try? await library.getItems(userID: profile.userID, query: query).items
            guard sessionIsCurrent() else { return }
            if let items {
                let entry = FilterCache.SearchShelfEntry(fetchedAt: .now, items: items)
                FilterCache.shared.setSearchShelf(entry, shelf: .watchNext, identity: identity)
                shelves.watchNext = entry
                televisionShelves = shelves
            }
        }
        let recentItems = await recent
        guard sessionIsCurrent() else { return }
        if let recentItems {
            shelves.newReleases = recentItems
            shelves.loadedAt = .now
            televisionShelves = shelves
        }
        let genreItems = await genres
        guard sessionIsCurrent(), let genreItems else { return }
        shelves.genres = FilterCache.shared.prepareGenreCatalog(genreItems, identity: identity)
        shelves.loadedAt = .now
        televisionShelves = shelves
    }

    @concurrent private static func cachedShelves(identity: CacheIdentity, profile: ProfileKey) async -> TelevisionShelves {
        let cached = FilterCache.shared.searchShelf(.watchNext, identity: identity)
        return TelevisionShelves(profile: profile, watchNext: cached?.canDisplay() == true ? cached : nil,
                                 genres: FilterCache.shared.genreCatalog(identity: identity) ?? [])
    }

    private func loadTelevisionPopularity(_ profile: ProfileKey, force: Bool = false) async {
        let client = dependencies.jellyfinClient
        let token = client.accessToken
        let identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
        func sessionIsCurrent() -> Bool {
            !Task.isCancelled && appState.profileKey == profile && client.accessToken == token
        }

        if currentPopularity == nil, let cached = await Self.cachedPopularity(identity: identity), sessionIsCurrent() {
            televisionPopularity = TelevisionPopularity(profile: profile, loadedAt: cached.fetchedAt, items: cached.items)
        }
        guard sessionIsCurrent() else { return }
        if !force, let feed = currentPopularity {
            let interval = feed.items == nil ? HomeViewModel.refreshStaleSeconds
                : FilterCache.SearchShelf.monthlyPopular.refreshInterval
            guard Date.now.timeIntervalSince(feed.loadedAt) >= interval else { return }
        }

        let cache = FilterCache.shared
        let reporting = JellyfinPlaybackReporting(client: client)
        let feed: TelevisionPopularity
        do {
            let items = try await reporting.monthlyPopularTitles(for: profile,
                isAdministrator: appState.activeUser?.policy?.isAdministrator == true, isCurrent: sessionIsCurrent)
            guard sessionIsCurrent() else { return }
            cache.setSearchShelf(.init(fetchedAt: .now, items: items), shelf: .monthlyPopular, identity: identity)
            feed = TelevisionPopularity(profile: profile, loadedAt: .now, items: items)
        } catch is CancellationError {
            return
        } catch let error as APIError where error.isUnauthorized || error.isNotFound {
            guard sessionIsCurrent() else { return }
            cache.removeSearchShelf(.monthlyPopular, identity: identity)
            feed = TelevisionPopularity(profile: profile, loadedAt: .now, items: nil,
                unavailableMessage: error.isNotFound ? "search.mobile.popular.pluginRequired"
                    : "search.mobile.popular.unavailable")
        } catch {
            guard sessionIsCurrent(), currentPopularity?.items == nil else { return }
            feed = TelevisionPopularity(profile: profile, loadedAt: .now, items: nil,
                                        unavailableMessage: "search.mobile.popular.unavailable")
        }
        televisionPopularity = feed
    }

    @concurrent private static func cachedPopularity(identity: CacheIdentity) async -> FilterCache.SearchShelfEntry? {
        let entry = FilterCache.shared.searchShelf(.monthlyPopular, identity: identity)
        return entry?.canDisplay() == true ? entry : nil
    }

    private func loadTelevisionPremieres(_ identity: PremiereIdentity) async {
        if let feed = visiblePremieres, feed.showsShelf, Calendar.current.isDateInToday(feed.fetchedAt) { return }
        let premieres = await MobileSearchPremiere.upcoming(using: dependencies, profile: identity.profile) {
            premiereIdentity == identity
        }
        guard !Task.isCancelled, premiereIdentity == identity else { return }
        televisionPremieres = premieres
        loadedPremieres = identity
    }
    #endif

    #if !os(tvOS)
    private func resultsView(vm: SearchViewModel) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            resultsStack(vm: vm)
        }
        // Scrolling the hits is the other way out of the keyboard, and it keeps the query.
        .scrollDismissesKeyboard(.immediately)
        .drivesShellBar()
    }
    #endif

    private func resultsStack(vm: SearchViewModel) -> some View {
        let library = vm.jellyfinResults
        let catalog = seerrBrowsingEnabled ? vm.seerrResults : []
        let tab = vm.resultsTab(hasLibrary: !library.isEmpty, hasRequests: !catalog.isEmpty,
                                offersRequests: seerrBrowsingEnabled)
        return LazyVStack(alignment: .leading, spacing: 24) {
            if seerrBrowsingEnabled {
                SearchResultsTabs(selection: tab) { vm.selectedResultsTab = $0 }
                    .padding(.leading, leadingInset)
                    .padding(.trailing, metrics.rowInset)
            }
            SearchResultsContent(sections: vm.sections, onSelectProvider: {
                destination = .provider($0, isStudio: $1)
            }) {
                if tab == .library && !library.isEmpty {
                    librarySection(items: library)
                } else if tab == .requests && !catalog.isEmpty {
                    catalogSection(items: catalog)
                } else if vm.isSearching || !vm.sections.hasOtherResults {
                    emptyState(vm: vm).frame(minHeight: 160)
                }
            } people: {
                peopleSection(people: vm.peopleResults)
            }
        }
        .padding(.vertical, 20)
    }

    private func librarySection(items: [JellyfinItem]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            RowScrollView(leading: leadingInset, trailing: 50, vertical: 20) {
                LazyHStack(spacing: 30) {
                    ForEach(items) { item in
                        FocusableCard(opensMenuOnHold: true) {
                            destination = .library(item)
                        } content: { isFocused in
                            MediaCard(
                                item: item,
                                imageURL: dependencies.jellyfinImageService.imageURL(
                                    itemID: item.id,
                                    serverID: item.serverID,
                                    imageType: .primary,
                                    tag: item.imageTags?.primary,
                                    maxWidth: ImageWidth.card
                                ),
                                style: .poster,
                                isFocused: isFocused
                            )
                        }
                        .mediaContextMenu(for: item) { destination = .library($0) }
                    }
                }
                .enrichesPosterBadges(items)
            }
            // .focusSection() so vertical nav crosses row boundaries when geometry doesn't line up (right-side catalog card over a one-item library row); else up-press finds nothing overhead and dies.
            .focusSectionCompat()
        }
    }

    /// Reuses the cast strip, so the portraits, focus ring and tier sizing are the ones the detail
    /// pages already ship; only the heading is drawn here to match the neighbouring sections.
    private func peopleSection(people: [PersonSearchHit]) -> some View {
        let members = people.map { personMember($0, role: $0.catalog?.knownForSummary) }

        return VStack(alignment: .leading, spacing: 12) {
            sectionHeader(icon: "person.2.fill", title: "search.section.people", tint: .purple)
                .padding(.leading, leadingInset)
                .padding(.trailing, 50)

            MediaCastRow(title: nil, members: members, inset: leadingInset) { member in
                destination = .person(PersonRoute(member: member))
            }
        }
        .focusSectionCompat()
    }

    private func personMember(_ person: PersonSearchHit, role: String? = nil) -> CastMember {
        let portrait = person.portrait
        return CastMember(id: person.id, name: person.name, role: role, imageURL: personPortraitURL(portrait),
                          personID: person.tmdbID, jellyfinPersonID: person.person?.id,
                          confirmedName: person.confirmedName, portrait: portrait)
    }

    private func personPortraitURL(_ portrait: PersonPortrait?) -> URL? {
        portrait?.imageURL(jellyfin: dependencies.jellyfinImageService, maxWidth: metrics.castImageWidth,
                           seerr: dependencies.seerrImageURLs)
    }

    private func catalogSection(items: [SeerrMedia]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            RowScrollView(leading: leadingInset, trailing: 50, vertical: 20) {
                LazyHStack(spacing: 30) {
                    // stableKey not id: Seerr's multi-search mixes movies and shows, and the bare
                    // TMDB id collides across the two namespaces (Audit 2026-09-25 BROWSE-8), the
                    // same reason PersonDetailView's filmography row keys on it.
                    ForEach(items, id: \.stableKey) { media in
                        FocusableCard {
                            destination = .catalog(media)
                        } content: { isFocused in
                            SeerrMediaCard(media: media, isFocused: isFocused)
                        }
                    }
                }
            }
            .focusSectionCompat()
        }
    }

    private func sectionHeader(icon: String, title: LocalizedStringKey, tint: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.headline)
                .foregroundStyle(tint)
            Text(title)
                .font(.title3)
                .fontWeight(.semibold)
        }
    }

    @ViewBuilder
    private func emptyState(vm: SearchViewModel) -> some View {
        if vm.isSearching {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage = vm.errorMessage {
            VStack(spacing: 12) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 48))
                    .foregroundStyle(.tint)
                Text(errorMessage)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 500)
                #if os(tvOS)
                Button("home.retry") { vm.scheduleSearch() }
                    .buttonStyle(.glass)
                    .tint(.primary)
                #endif
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if vm.query.trimmingCharacters(in: .whitespacesAndNewlines).count < 2 {
            VStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 48))
                    .foregroundStyle(.secondary)
                Text("search.hint.startTyping")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                if !appState.isSeerrConnected {
                    Text("search.hint.connectSeerr")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 500)
                        .padding(.top, 8)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "questionmark.circle")
                    .font(.system(size: 48))
                    .foregroundStyle(.secondary)
                Text("search.empty.noResults")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func bootstrap() {
        guard viewModel == nil, let userID = appState.activeUser?.id else { return }
        viewModel = SearchViewModel(
            itemService: dependencies.jellyfinItemService,
            seerrSearchService: seerrBrowsingEnabled ? dependencies.seerrSearchService : nil,
            userID: userID,
            sources: dependencies.searchSources(activeUserID: userID)
        )
        viewModel?.openSharedTitle = { [weak appState] title in
            appState?.openExternalDestination(.sharedTitle(title))
        }
    }
}

#if os(tvOS)
/// Hands focus to the search keyboard when a click on the top bar asks the page for it. SwiftUI has
/// no way to do that on tvOS (`searchFocused` is unavailable there) and the shell's focus reset only
/// reaches SwiftUI views, so a click on the Search tab left focus on the tab. This view sits in the
/// results, which `.searchable` hosts inside its UISearchContainerViewController, so the container
/// is up its responder chain.
private struct SearchKeyboardFocuser: UIViewRepresentable {
    let request: Int

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        guard context.coordinator.handled != request else { return }
        context.coordinator.handled = request
        DispatchQueue.main.async {
            var responder: UIResponder? = view
            while let current = responder, !(current is UISearchContainerViewController) {
                responder = current.next
            }
            guard let container = responder as? UISearchContainerViewController,
                  let system = UIFocusSystem.focusSystem(for: container) else { return }
            system.requestFocusUpdate(to: container.searchController)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(handled: request)
    }

    final class Coordinator {
        var handled: Int
        init(handled: Int) { self.handled = handled }
    }
}
#endif
