import SwiftUI

/// A paged grid scoped to one Seerr collection.
struct CatalogFilteredGridView: View {
    let filter: CatalogFilter
    let cacheIdentity: CacheIdentity?
    let catalog: CatalogViewModel?

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass

    @State private var items: [SeerrMedia]
    @State private var page: Int
    @State private var totalPages: Int
    @State private var isLoadingMore = false
    @State private var isRefreshing = false
    @State private var errorMessage: String?
    @State private var selectedMedia: SeerrMedia?
    #if os(tvOS)
    @State private var preview: TVCatalogSelection?
    #endif
    @State private var browsing = CatalogBrowseState()
    @State private var pageOrder: PageOrder
    @State private var loadGeneration = 0
    @FocusState private var searchFocused: Bool

    private struct PageOrder: Equatable {
        let filter: CatalogFilter
        let serverSort: LibrarySort?
    }

    private struct SearchScan: Equatable {
        let order: PageOrder
        let query: String
        let mediaType: SeerrMediaType?
        let availability: CatalogBrowseOptions.Availability
        let isReady: Bool
    }

    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }

    private var showsReleaseDetails: Bool {
        if case .browse(let section) = filter { return section.isUpcoming }
        return false
    }

    private var requestedOrder: PageOrder {
        let sort = browsing.options.sort
        let serverSort = filter.sortableSources.isEmpty || sort?.key == .title ? nil : sort
        return PageOrder(filter: filter, serverSort: serverSort)
    }

    private var searchScan: SearchScan {
        SearchScan(order: requestedOrder, query: browsing.query, mediaType: browsing.options.mediaType,
                   availability: browsing.options.availability,
                   isReady: pageOrder == requestedOrder && page > 0 && !isRefreshing)
    }

    private var hasMore: Bool { pageOrder == requestedOrder && page > 0 && page < totalPages }
    private var isLoading: Bool {
        pageOrder != requestedOrder || (items.isEmpty && errorMessage == nil && (page == 0 || isRefreshing))
    }

    private var visibleItems: [SeerrMedia] {
        guard pageOrder == requestedOrder else { return [] }
        let matches = items.filter { browsing.options.includes($0, matching: browsing.query) }
        if pageOrder.serverSort != nil && filter.sortableSources.count == 1 { return matches }
        return browsing.options.ordered(matches)
    }

    private var controls: some View {
        CatalogBrowseControls(state: $browsing, showsMediaType: filter.hasMixedMedia, showsAvailability: true)
    }

    init(filter: CatalogFilter, cacheIdentity: CacheIdentity?, catalog: CatalogViewModel? = nil) {
        self.filter = filter
        self.cacheIdentity = cacheIdentity
        self.catalog = catalog
        _pageOrder = State(initialValue: PageOrder(filter: filter, serverSort: nil))
        // Hydrate before the first render, then revalidate page one in the background.
        let cached = cacheIdentity.flatMap {
            FilterCache.shared.catalogPage(filterKey: filter.cacheKey, identity: $0)
        }
        _items = State(initialValue: cached?.items ?? [])
        _page = State(initialValue: cached == nil ? 0 : 1)
        _totalPages = State(initialValue: cached?.totalPages ?? 1)
    }

    var body: some View {
        let order = requestedOrder
        let scan = searchScan
        content
            .hidesShellTabBar()
            #if os(tvOS)
            .catalogCover(item: $preview) { selection in
                TVCatalogPosterPage(selection: selection, catalog: catalog)
            }
            #endif
            .navigationDestination(item: $selectedMedia) { media in
                #if os(tvOS)
                CatalogDetailView(media: media, opensLibraryDetail: true)
                    .detailCoverPush()
                #else
                CatalogDetailView(media: media)
                    .detailCoverPush()
                #endif
            }
            .task(id: order) { await refreshFirstPage(for: order) }
            .task(id: scan) { await scanMoreIfNeeded(scan) }
    }

    #if os(iOS) || os(tvOS)
    private func gridBanner(_ entries: [SeerrMedia]) -> AnyView? {
        #if os(tvOS)
        guard !isLoading, !browsing.showsSearch,
              let first = entries.first,
              let selection = TVCatalogSelection(filter: filter, items: TVBrowseHighlights.firstPage(entries),
                                                 selected: first) else { return nil }
        return AnyView(TVCatalogPosterPage(selection: selection, catalog: catalog, isBanner: true,
                                           covered: preview != nil || selectedMedia != nil)
            .id(selection.items.map(\.stableKey)))
        #else
        return nil
        #endif
    }
    #endif

    @ViewBuilder
    private var content: some View {
        let entries = visibleItems
        let prefetchKeys = Set(entries.suffix(12).map(\.stableKey))
        #if os(iOS) || os(tvOS)
        MobileHomeArtworkGrid(title: Text(verbatim: filter.displayName), style: .poster,
                              search: browsing.showsSearch ? $browsing.searchText : nil,
                              action: .control(AnyView(controls)), searchFocus: $searchFocused,
                              emptyContent: entries.isEmpty ? AnyView(status) : nil,
                              footer: AnyView(paginationControl(hasVisibleItems: !entries.isEmpty)),
                              banner: gridBanner(entries), isLoading: isLoading) { size in
            ForEach(entries, id: \.stableKey) { media in
                itemCard(media, width: size.width, canPrefetch: prefetchKeys.contains(media.stableKey))
            }
        }
        #else
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack {
                    Text(filter.displayName).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                    Spacer()
                    controls
                }
                .padding(.top, 32)
                if browsing.showsSearch {
                    TextField("tab.search", text: $browsing.searchText)
                        .textFieldStyle(.roundedBorder)
                        .focused($searchFocused)
                        .task { searchFocused = true }
                        .frame(maxWidth: 420)
                }
                if entries.isEmpty {
                    status
                } else {
                    let minimum = metrics.gridColumnMinimum(cardScale: dependencies.appearancePreferences.cardScale)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: metrics.gridSpacing)],
                              spacing: metrics.gridSpacing) {
                        ForEach(entries, id: \.stableKey) { media in
                            itemCard(media, canPrefetch: prefetchKeys.contains(media.stableKey))
                        }
                    }
                }
                paginationControl(hasVisibleItems: !entries.isEmpty)
            }
            .padding(.horizontal, metrics.gridInset)
            .padding(.bottom, 24)
        }
        #endif
    }

    @ViewBuilder
    private var status: some View {
        if isLoading || isLoadingMore {
            ProgressView().frame(maxWidth: .infinity, minHeight: 160)
        } else if let errorMessage {
            ContentUnavailableView {
                Label("catalog.browse.unavailable", systemImage: "exclamationmark.triangle")
            } description: {
                Text(errorMessage)
            } actions: {
                if !hasMore {
                    Button("home.retry") { Task { await refreshFirstPage(for: requestedOrder) } }
                        .buttonStyle(.glass)
                        .tint(.primary)
                }
            }
        } else if browsing.narrowsResults && hasMore {
            ContentUnavailableView("catalog.browse.noMatchesYet", systemImage: "magnifyingglass")
        } else if !browsing.query.isEmpty {
            ContentUnavailableView.search(text: browsing.query)
        } else if browsing.options.narrowsResults {
            ContentUnavailableView("library.filter.noMatch", systemImage: "line.3.horizontal.decrease")
        } else {
            ContentUnavailableView("search.empty.noResults", systemImage: "film")
        }
    }

    @ViewBuilder
    private func paginationControl(hasVisibleItems: Bool) -> some View {
        if hasMore && !isRefreshing {
            if isLoadingMore && hasVisibleItems {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 12)
            } else if !isLoadingMore {
                let title: LocalizedStringKey = if errorMessage != nil {
                    "home.retry"
                } else if browsing.narrowsResults {
                    "catalog.browse.searchMore"
                } else {
                    "catalog.browse.loadMore"
                }
                Button(title) {
                    Task { await loadMore(lookingForMatches: browsing.narrowsResults) }
                }
                .buttonStyle(.glass)
                .tint(.primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
        }
    }

    private func itemCard(_ media: SeerrMedia, width: CGFloat? = nil, canPrefetch: Bool) -> some View {
        #if os(iOS) || os(tvOS)
        let presentation: MediaCardPresentation = browsing.showsSearch || browsing.options != CatalogBrowseOptions()
            ? .standard : .artworkOnly
        #else
        let presentation: MediaCardPresentation = .standard
        #endif
        return FocusableCard(action: {
            #if os(tvOS)
            if let selection = TVCatalogSelection(filter: filter, items: visibleItems, selected: media) {
                preview = selection
                return
            }
            #endif
            selectedMedia = media
        }, exposesButtonSemantics: width != nil) { focused in
            SeerrMediaCard(media: media, isFocused: focused, presentation: presentation,
                           artworkWidth: width, showsReleaseDetails: showsReleaseDetails)
        }
        .onAppear {
            if canPrefetch, !browsing.narrowsResults, errorMessage == nil {
                Task { await loadMore() }
            }
        }
    }

    // MARK: - Pagination

    private func refreshFirstPage(for order: PageOrder) async {
        guard order == requestedOrder else { return }
        loadGeneration += 1
        let generation = loadGeneration
        if pageOrder != order {
            let cached = order.serverSort == nil
                ? cacheIdentity.flatMap { FilterCache.shared.catalogPage(filterKey: order.filter.cacheKey, identity: $0) }
                : nil
            items = cached?.items ?? []
            page = cached == nil ? 0 : 1
            totalPages = cached?.totalPages ?? 1
            pageOrder = order
        }
        errorMessage = nil
        isLoadingMore = false
        isRefreshing = true
        defer { if generation == loadGeneration { isRefreshing = false } }

        do {
            let result = try await fetchPage(1, order: order)
            guard !Task.isCancelled, generation == loadGeneration, order == requestedOrder else { return }
            let keys = result.results.map(\.stableKey)
            if page <= 1 || keys.isEmpty || items.prefix(keys.count).map(\.stableKey) != keys {
                items = result.results
                page = 1
            } else {
                // Refresh the content even if the IDs still match, keeping already loaded pages.
                items.replaceSubrange(items.startIndex..<keys.count, with: result.results)
            }
            totalPages = result.totalPages
            if order.serverSort == nil, !(showsReleaseDetails && catalog != nil), let cacheIdentity {
                FilterCache.shared.setCatalogPage(result.results, totalPages: result.totalPages,
                                                 filterKey: order.filter.cacheKey, identity: cacheIdentity)
            }
        } catch {
            if !Task.isCancelled, generation == loadGeneration, order == requestedOrder, items.isEmpty {
                errorMessage = ErrorText.user(for: error)
            }
        }
    }

    /// Fetch further pages when filtering hides the cards that normally trigger prefetch.
    private func scanMoreIfNeeded(_ scan: SearchScan) async {
        guard scan.isReady, browsing.narrowsResults, visibleItems.isEmpty, hasMore else { return }
        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        guard scan == searchScan, visibleItems.isEmpty else { return }
        await loadMore(lookingForMatches: true)
    }

    private func loadMore(lookingForMatches: Bool = false) async {
        guard hasMore, !isLoadingMore, !isRefreshing else { return }
        let order = requestedOrder
        let generation = loadGeneration
        let scan = searchScan
        isLoadingMore = true
        defer { if generation == loadGeneration { isLoadingMore = false } }
        errorMessage = nil
        do {
            // A short batch leaves users in control of how far to search a large collection.
            for _ in 0..<(lookingForMatches ? 3 : 1) {
                let nextPage = page + 1
                let result = try await fetchPage(nextPage, order: order)
                guard !Task.isCancelled, order == requestedOrder, generation == loadGeneration else { return }
                var existing = Set(items.map(\.stableKey))
                let additions = result.results.filter { existing.insert($0.stableKey).inserted }
                items.append(contentsOf: additions)
                page = nextPage
                totalPages = result.totalPages
                if !hasMore || scan != searchScan ||
                    additions.contains(where: { browsing.options.includes($0, matching: browsing.query) }) { break }
            }
        } catch {
            if !Task.isCancelled, order == requestedOrder, generation == loadGeneration {
                errorMessage = ErrorText.user(for: error)
            }
        }
    }

    private func fetchPage(_ page: Int, order: PageOrder) async throws -> SeerrDiscoverResult {
        let service = dependencies.seerrDiscoverService
        let sources = order.filter.sortableSources
        if let sort = order.serverSort, let first = sources.first {
            if let second = sources.dropFirst().first {
                async let movies = service.sortedPage(source: first, sort: sort, page: page)
                async let series = service.sortedPage(source: second, sort: sort, page: page)
                let (moviePage, seriesPage) = try await (movies, series)
                return merge(moviePage, seriesPage, page: page)
            }
            return try await service.sortedPage(source: first, sort: sort, page: page)
        }
        switch order.filter {
        case .browse(let section):
            if section.isUpcoming, page == 1, let catalog {
                return try await catalog.upcomingFirstPage(for: section)
            }
            return try await service.browse(section, page: page)
        case .movieGenre(let id, _):
            return try await service.moviesByGenre(genreID: id, page: page)
        case .tvGenre(let id, _):
            return try await service.tvByGenre(genreID: id, page: page)
        case .movieStudio(let id, _):
            return try await service.moviesByStudio(studioID: id, page: page)
        case .tvNetwork(let id, _):
            return try await service.tvByNetwork(networkID: id, page: page)
        case .streamingService(let providerID, _, let region):
            async let movies = service.moviesByWatchProvider(providerID: providerID, region: region, page: page)
            async let series = service.tvByWatchProvider(providerID: providerID, region: region, page: page)
            let (moviePage, seriesPage) = try await (movies, series)
            return merge(moviePage, seriesPage, page: page)
        }
    }

    private func merge(_ movies: SeerrDiscoverResult, _ series: SeerrDiscoverResult, page: Int) -> SeerrDiscoverResult {
        SeerrDiscoverResult(page: page, totalPages: max(movies.totalPages, series.totalPages),
                            totalResults: movies.totalResults + series.totalResults, results: movies.results + series.results)
    }
}

struct CatalogBrowseState {
    var options = CatalogBrowseOptions()
    var showsSearch = false
    var searchText = ""

    var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }
    var narrowsResults: Bool { !query.isEmpty || options.narrowsResults }

    func directoryEntries<Entry>(_ entries: [Entry], named name: (Entry) -> String) -> [Entry] {
        let matches = entries.filter { CatalogBrowseOptions.matches(query, titles: [name($0)]) }
        guard let sort = options.sort else { return matches }
        return matches.sorted {
            let order = name($0).localizedStandardCompare(name($1))
            return sort.descending ? order == .orderedDescending : order == .orderedAscending
        }
    }
}

struct CatalogBrowseControls: View {
    @Binding var state: CatalogBrowseState
    var sortKeys: [LibrarySortKey] = [.title, .releaseDate, .rating]
    var showsMediaType = false
    var showsAvailability = false

    var body: some View {
        HStack(spacing: 8) {
            Button {
                state.showsSearch.toggle()
                if !state.showsSearch { state.searchText = "" }
            } label: {
                CatalogBrowseControlIcon(symbol: state.showsSearch ? "xmark" : "magnifyingglass", active: state.showsSearch)
            }
            .accessibilityLabel(Text(state.showsSearch ? LocalizedStringKey("common.close") : "tab.search"))
            .accessibilityIdentifier("catalog.browse.search")

            filterMenu
                .accessibilityLabel(Text("library.mobile.filters"))
                .accessibilityIdentifier("catalog.browse.filters")
        }
        #if os(tvOS)
        .tvIconButtonStyle()
        #else
        .buttonStyle(.plain)
        #endif
        .fixedSize(horizontal: true, vertical: false)
    }

    private var filterMenu: some View {
        Menu {
            Menu("library.sort.action") {
                choice(Text("catalog.browse.defaultOrder"), selected: state.options.sort == nil) { state.options.sort = nil }
                ForEach(sortKeys, id: \.self) { key in
                    choice(Text(verbatim: key.localizedLabel), selected: key == state.options.sort?.key) {
                        if state.options.sort?.key != key {
                            state.options.sort = LibrarySort(key: key, descending: key.startsDescending)
                        }
                    }
                }
                if let sort = state.options.sort {
                    Divider()
                    Button {
                        state.options.sort = sort.toggled(to: sort.key)
                    } label: {
                        Label(sort.key.localizedDirection(descending: !sort.descending),
                              systemImage: sort.descending ? "arrow.up" : "arrow.down")
                    }
                }
            }
            if showsMediaType {
                Menu("catalog.browse.mediaType") {
                    choice(Text("library.filter.all"), selected: state.options.mediaType == nil) {
                        state.options.mediaType = nil
                    }
                    choice(Text("search.mobile.movies"), selected: state.options.mediaType == .movie) {
                        state.options.mediaType = .movie
                    }
                    choice(Text("search.mobile.shows"), selected: state.options.mediaType == .tv) {
                        state.options.mediaType = .tv
                    }
                }
            }
            if showsAvailability {
                Menu("catalog.browse.availability") {
                    ForEach(CatalogBrowseOptions.Availability.allCases, id: \.self) { availability in
                        choice(Text(availability.title), selected: state.options.availability == availability) {
                            state.options.availability = availability
                        }
                    }
                }
            }
            if state.options != CatalogBrowseOptions() {
                Divider()
                Button("library.filter.clearAll") { state.options = CatalogBrowseOptions() }
            }
        } label: {
            CatalogBrowseControlIcon(symbol: "line.3.horizontal.decrease", active: state.options != CatalogBrowseOptions())
        }
        #if os(tvOS)
        .menuStyle(.button)
        #elseif os(macOS)
        .menuIndicator(.hidden)
        #endif
    }

    private func choice(_ label: Text, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected {
                Label { label } icon: { Image(systemName: "checkmark") }
            } else {
                label
            }
        }
    }

}

struct CatalogBrowseControlIcon: View {
    let symbol: String
    var active = false

    var body: some View {
        let glass = active ? Glass.regular.tint(.primary.opacity(0.22)) : .regular
        let diameter: CGFloat = {
            #if os(tvOS)
            54
            #else
            44
            #endif
        }()
        Image(systemName: symbol)
            .font(.headline)
            #if os(tvOS)
            .tvIconButtonFace(diameter: diameter, glass: glass)
            #else
            .foregroundStyle(.primary)
            .frame(width: diameter, height: diameter)
            .glassEffect(glass.interactive(), in: .circle)
            #endif
    }
}
