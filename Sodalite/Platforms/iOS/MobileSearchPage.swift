import SwiftUI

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

    func destination(profile: ProfileKey?) -> some View {
        let showsMediaList = switch self {
        case .unwatched: true
        default: false
        }
        let cacheScope: FilterCacheScope?
        let isGenre: Bool
        if case .genre = self { isGenre = true } else { isGenre = false }
        if case .genre(let genre) = self, let profile {
            cacheScope = FilterCacheScope(key: FilterCacheKey.Home.genre(name: genre.name),
                                          identity: CacheIdentity(serverID: profile.serverID, userID: profile.userID))
        } else {
            cacheScope = nil
        }
        return FilteredGridView(title: title, query: query(limit: 50), cacheScope: cacheScope, sortScope: sortScope(profile: profile),
                                usesMobileBrowseStyle: true, initialSort: sort, showsMobileMediaList: showsMediaList,
                                usesBackdropFallback: isGenre)
    }
}

struct MobileSearchPage: View {
    @Bindable var viewModel: SearchViewModel
    @Binding var isEditing: Bool
    let onSelectLibrary: (JellyfinItem) -> Void
    let onSelectCatalog: (SeerrMedia) -> Void
    let onSelectPerson: (PersonRoute) -> Void
    let onOpenLibrarySection: (MobileSearchLibrarySection) -> Void

    @Environment(\.appState) private var appState
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPageIsShown) private var isShown
    @Environment(\.detailCoverStack) private var coverStack
    @Environment(\.scenePhase) private var scenePhase
    @State private var library = LibraryFeed()
    @State private var watchNext: FilterCache.SearchShelfEntry?
    @State private var upcoming: [MobileSearchPremiere] = []
    @State private var monthly: MonthlyFeed?
    @State private var selectedPopularity = Popularity.movies
    @State private var expandedSection: ExpandedSection?
    @State private var loadedLibrary: ProfileKey?
    @State private var genresRefreshedAt: Date?
    @State private var loadedCatalog: CatalogIdentity?
    @State private var isLoadingLibrary = true
    @State private var isLoadingWatchNext = true
    @State private var isLoadingCatalog = false

    private enum Popularity: Hashable {
        case movies, shows

        var type: ItemType { self == .movies ? .movie : .series }

        var subtitle: LocalizedStringKey {
            self == .movies ? "search.mobile.popular.subtitle" : "search.mobile.popular.seriesSubtitle"
        }
    }
    private enum ExpandedSection: Hashable, Identifiable {
        case premieres, genres, popular(Popularity)
        var id: Self { self }
    }
    private struct CatalogIdentity: Equatable {
        let profile: ProfileKey
        let server: String
    }
    private struct LibraryFeed {
        var recent: [JellyfinItem] = []
        var genres: [JellyfinGenre] = []
    }
    private struct MonthlyFeed {
        let profile: ProfileKey
        let loadedAt: Date
        let items: [JellyfinItem]?
        let unavailableMessage: LocalizedStringKey?
    }

    private var metrics: LayoutMetrics { LayoutMetrics.current(sizeClass) }
    private var query: String { viewModel.query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var visibleProfile: ProfileKey? { isShown && scenePhase == .active ? appState.profileKey : nil }
    private var suggestionsItems: [JellyfinItem] { watchNext?.items ?? [] }
    private var catalogIdentity: CatalogIdentity? {
        guard SeerrSurfacePolicy.browsingEnabled(appState: appState, appearance: dependencies.appearancePreferences),
              let profile = appState.profileKey, let server = appState.activeSeerrServer?.id else { return nil }
        return CatalogIdentity(profile: profile, server: server)
    }

    private var hasDiscoveryContent: Bool {
        !suggestionsItems.isEmpty || !library.recent.isEmpty || !library.genres.isEmpty
            || !upcoming.isEmpty || !(currentMonthly?.items?.isEmpty ?? true)
    }

    private var isLoadingDiscovery: Bool {
        !hasDiscoveryContent && (isLoadingLibrary || isLoadingWatchNext || isLoadingCatalog
                                  || (appState.profileKey != nil && currentMonthly == nil))
    }

    private var currentMonthly: MonthlyFeed? {
        monthly?.profile == appState.profileKey ? monthly : nil
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        Text("tab.search").font(.largeTitle.bold())
                            .padding(.horizontal, metrics.rowInset)
                            .padding(.top, 10)
                            .accessibilityAddTraits(.isHeader)
                            .id("search-top")
                        Section {
                            Group {
                                if query.isEmpty { discovery(width: geometry.size.width) }
                                else { searchResults(width: geometry.size.width) }
                            }
                            .mobileLoadingTransition(query.isEmpty ? isLoadingDiscovery : viewModel.isSearching)
                        } header: {
                            searchField
                        }
                    }
                    .padding(.bottom, 30)
                }
                .scrollDismissesKeyboard(.interactively)
                .scrollEdgeEffectHidden(true, for: .top)
                .onChange(of: query) { old, new in
                    viewModel.scheduleSearch()
                    if old.isEmpty || new.isEmpty { reader.scrollTo("search-top", anchor: .top) }
                }
            }
        }
        .background { pageBackground.ignoresSafeArea() }
        .task(id: visibleProfile) {
            guard let profile = visibleProfile else { return }
            if loadedLibrary == profile {
                if let genresRefreshedAt,
                   Date.now.timeIntervalSince(genresRefreshedAt) < HomeViewModel.refreshStaleSeconds { return }
                if let input = try? await dependencies.jellyfinLibraryService.getGenreCatalogSource(userID: profile.userID) {
                    updateGenreCatalog(input, profile: profile)
                }
                return
            }
            let identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
            library = LibraryFeed(genres: FilterCache.shared.genreCatalog(identity: identity) ?? [])
            genresRefreshedAt = nil
            await loadLibrary(profile)
        }
        .task(id: visibleProfile) {
            guard let profile = visibleProfile else { return }
            await loadWatchNext(profile)
        }
        .task(id: visibleProfile) {
            guard let profile = visibleProfile else { return }
            await loadPopularity(profile)
        }
        .task(id: isShown ? catalogIdentity : nil) {
            guard let identity = catalogIdentity else {
                upcoming = []
                loadedCatalog = nil
                isLoadingCatalog = false
                return
            }
            guard isShown, identity != loadedCatalog else { return }
            upcoming = []
            await loadCatalog(identity)
        }
        .navigationDestination(item: $expandedSection) { section in
            expandedPage(section).detailCoverPush(hidesTabBar: false)
        }
    }

    private var searchField: some View {
        MobileGlassSearchField(text: $viewModel.query, isEditing: $isEditing,
                               placeholder: String(localized: "search.mobile.prompt"),
                               accessibilityID: "mobile.search.query")
            .padding(.horizontal, metrics.rowInset)
            .padding(.vertical, 6)
            .background(pageBackground)
    }

    private func discovery(width: CGFloat) -> some View {
        LazyVStack(alignment: .leading, spacing: 26) {
            if appState.profileKey != nil, isLoadingWatchNext || !suggestionsItems.isEmpty {
                suggestions(width: width)
            }
            if appState.profileKey != nil { popularity(currentMonthly) }
            if !upcoming.isEmpty { premieres }
            if !library.recent.isEmpty { newReleases }
            if let profile = appState.profileKey, !library.genres.isEmpty { genres(profile: profile) }
            if !hasDiscoveryContent, !isLoadingDiscovery {
                if loadedLibrary == nil && loadedCatalog == nil && watchNext == nil {
                    ContentUnavailableView {
                        Label("tab.search", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text("search.error.connection")
                    } actions: {
                        Button("home.retry") { Task { await reloadDiscovery() } }
                    }
                } else {
                    ContentUnavailableView("search.mobile.discovery.empty", systemImage: "film.stack")
                }
            }
        }
        .padding(.top, 2)
    }

    private func suggestions(width: CGFloat) -> some View {
        let tileWidth = max(160, min(width * 0.82, metrics.posterSize.width * 2.6))
        let isLoading = suggestionsItems.isEmpty
        return shelf(title: Text("search.mobile.watchNext"), subtitle: "search.mobile.watchNext.subtitle",
                     open: isLoading ? nil : { open(.unwatched) }) {
            if isLoading {
                ForEach(0..<3) { _ in
                    MobileLoadingArtwork()
                        .frame(width: tileWidth, height: tileWidth * 1.5)
                        .clipShape(.rect(cornerRadius: 18))
                        .transition(.opacity)
                }
            }
            ForEach(suggestionsItems.prefix(MobileBrowse.rankedPreviewLimit), id: \.originKey) { item in
                Button { select(item) } label: {
                    Color.Theme.surface
                        .frame(width: tileWidth, height: tileWidth * 1.5)
                        .overlay {
                            AsyncCachedImage(url: poster(item), showsLoadingArtwork: true) { image in
                                image.resizable().scaledToFill()
                            } placeholder: { Color.Theme.surfaceElevated }
                        }
                        .overlay(alignment: .bottom) {
                            suggestionDetails(item)
                                .frame(maxWidth: .infinity)
                                .padding(.horizontal, 13)
                                .padding(.bottom, 17)
                                .padding(.top, 58)
                                .background(.linearGradient(colors: [.clear, .black.opacity(0.93)],
                                                            startPoint: .top, endPoint: .bottom))
                        }
                        .clipShape(.rect(cornerRadius: 18))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: item.name))
                .mediaContextMenu(for: item, open: select)
                .transition(.opacity)
            }
        }
        .mobileLoadingTransition(isLoading)
    }

    private func suggestionDetails(_ item: JellyfinItem) -> some View {
        let metadata = [item.productionYear.map(String.init), item.displayGenres.first,
                        item.runTimeTicks.map(\.ticksToDurationDisplay)].compactMap { $0 }.joined(separator: " · ")
        return VStack(spacing: 7) {
            Text(verbatim: item.name).font(.title2.bold()).lineLimit(2)
            if !metadata.isEmpty { Text(verbatim: metadata).font(.footnote) }
            if let overview = item.overview, !overview.isEmpty {
                Text(verbatim: overview).foregroundStyle(.white.opacity(0.8)).font(.footnote).lineLimit(2)
            }
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.white)
    }

    private func popularity(_ feed: MonthlyFeed?) -> some View {
        let monthlyItems = feed?.items
        let items = monthlyItems?.filter { $0.type == selectedPopularity.type } ?? []
        return VStack(alignment: .leading, spacing: 11) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    MediaRowHeading(title: Text("search.mobile.popular"),
                                    action: items.count > MobileBrowse.rankedPreviewLimit ? {
                                        expand(.popular(selectedPopularity))
                                    } : nil)
                    Spacer(minLength: 0)
                    if feed == nil || monthlyItems != nil {
                        Picker("search.mobile.popular", selection: $selectedPopularity) {
                            Text("search.mobile.movies").tag(Popularity.movies)
                            Text("search.mobile.shows").tag(Popularity.shows)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .disabled(feed == nil)
                        .frame(width: 160)
                    }
                }
                Text(selectedPopularity.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, metrics.rowInset)

            if feed != nil, items.isEmpty {
                Text(feed?.unavailableMessage ?? "search.mobile.popular.empty")
                    .foregroundStyle(.secondary).font(.footnote)
                    .padding(.horizontal, metrics.rowInset)
            } else {
                MobileRankedPosterRow(isShown: isShown && coverStack?.isPushed != true) { width, animated in
                    if feed == nil {
                        ForEach(1...3, id: \.self) { rank in
                            MobileRankedPosterPlaceholder(rank: rank, width: width).transition(.opacity)
                        }
                    }
                    ForEach(Array(items.prefix(MobileBrowse.rankedPreviewLimit).enumerated()), id: \.element.originKey) { index, item in
                        MobileRankedPosterCard(rank: index + 1, title: item.name, width: width, animated: animated,
                                               onSelect: { select(item) }) {
                            MediaCard(item: item, imageURL: poster(item), presentation: .artworkOnly,
                                      artworkSize: CGSize(width: width, height: width * 1.5))
                        }
                        .mediaContextMenu(for: item, open: select)
                        .transition(.opacity)
                    }
                }
                .id(selectedPopularity)
            }
        }
        .mobileLoadingTransition(feed == nil)
    }

    private var premieres: some View {
        VStack(alignment: .leading, spacing: 12) {
            MediaRowHeading(title: Text("search.mobile.soon"), subtitle: "search.mobile.soon.subtitle",
                            action: { expand(.premieres) })
            ForEach(upcoming.prefix(2)) { premiere in
                MobileSearchPremiereCard(premiere: premiere, onSelect: select)
            }
        }
        .padding(.horizontal, metrics.rowInset)
    }

    private var newReleases: some View {
        shelf(title: Text("search.mobile.newReleases"), subtitle: "search.mobile.newReleases.subtitle",
              open: { open(.newReleases) }) {
            ForEach(library.recent.prefix(MobileBrowse.posterPreviewLimit), id: \.originKey) { item in
                Button { select(item) } label: {
                    MediaCard(item: item, imageURL: poster(item), presentation: .artworkOnly)
                }
                .buttonStyle(.plain)
                .mediaContextMenu(for: item, open: select)
            }
        }
    }

    private func genres(profile: ProfileKey) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            MediaRowHeading(title: Text("search.mobile.genres"), subtitle: "search.mobile.genres.subtitle",
                            action: { expand(.genres) })
                .padding(.horizontal, metrics.rowInset)
            MobileSearchGenreGrid(genres: Array(library.genres.prefix(MobileBrowse.genrePreviewLimit)), profile: profile,
                                  onSelect: { open(.genre($0)) })
        }
    }

    @ViewBuilder
    private func expandedPage(_ section: ExpandedSection) -> some View {
        switch section {
        case .premieres:
            MobileSearchPremieresPage(premieres: upcoming)
        case .genres:
            if let profile = appState.profileKey {
                MobileSearchGenresPage(genres: library.genres, profile: profile)
            }
        case .popular(let kind):
            MobileJellyfinShelfPage(title: Text("search.mobile.popular"),
                                    items: currentMonthly?.items?.filter { $0.type == kind.type } ?? [],
                                    style: .poster, imageURL: poster)
        }
    }

    @ViewBuilder
    private func searchResults(width: CGFloat) -> some View {
        if query.count < 2 {
            ContentUnavailableView("search.mobile.enterMore", systemImage: "magnifyingglass")
        } else {
            let searchable = suggestionsItems + library.recent
            var seen = Set(viewModel.jellyfinResults.map(\.originKey))
            let metadataMatches = searchable.filter { item in
                let matches = item.overview?.localizedStandardContains(query) == true
                    || item.genres?.contains(where: { $0.localizedStandardContains(query) }) == true
                    || item.displayGenres.contains(where: { $0.localizedStandardContains(query) })
                return matches && seen.insert(item.originKey).inserted
            }
            let libraryHits = viewModel.jellyfinResults + metadataMatches
            let catalogHits = SeerrLibraryDedupe.removing(viewModel.seerrResults, matching: libraryHits)
            let matchingGenres = library.genres.filter { $0.matchesSearch(query) }
            if viewModel.isSearching, libraryHits.isEmpty && catalogHits.isEmpty {
                let layout = resultLayout(width: width)
                MobileLoadingGrid(columns: layout.columns, rowSpacing: 15, reservesCaptionSpace: true)
                    .padding(.horizontal, metrics.rowInset)
            } else if libraryHits.isEmpty && catalogHits.isEmpty && viewModel.peopleResults.isEmpty && matchingGenres.isEmpty {
                if let message = viewModel.errorMessage {
                    ContentUnavailableView { Label("tab.search", systemImage: "wifi.exclamationmark") } description: { Text(message) }
                } else {
                    ContentUnavailableView.search(text: query)
                }
            } else {
                resultsGrid(width: width, libraryHits: libraryHits, catalogHits: catalogHits, matchingGenres: matchingGenres)
            }
        }
    }

    private func resultsGrid(width: CGFloat, libraryHits: [JellyfinItem], catalogHits: [SeerrMedia],
                             matchingGenres: [JellyfinGenre]) -> some View {
        let layout = resultLayout(width: width)
        let cardWidth = layout.cardWidth
        return VStack(alignment: .leading, spacing: 16) {
            if !matchingGenres.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(matchingGenres) { genre in
                            Button(genre.name) { open(.genre(genre)) }
                                .buttonStyle(.glass)
                                .tint(.primary)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
            LazyVGrid(columns: layout.columns, spacing: 15) {
                ForEach(libraryHits, id: \.originKey) { item in
                    resultCard(title: item.name, action: { select(item) }) {
                        MediaCard(item: item, imageURL: poster(item), presentation: .artworkOnly,
                                  artworkSize: CGSize(width: cardWidth, height: cardWidth * 1.5))
                    }
                    .mediaContextMenu(for: item, open: select)
                }
                ForEach(catalogHits, id: \.stableKey) { media in
                    resultCard(title: media.displayTitle, action: { select(media) }) {
                        SeerrMediaCard(media: media, presentation: .artworkOnly, artworkWidth: cardWidth)
                    }
                }
            }
            if !viewModel.peopleResults.isEmpty {
                Text("search.section.people").font(.headline)
                ForEach(viewModel.peopleResults) { person in
                    Button {
                        isEditing = false
                        onSelectPerson(PersonRoute(tmdbID: person.tmdbID, jellyfinPersonID: person.person?.id,
                                                   name: person.name))
                    } label: {
                        Label(person.name, systemImage: "person.crop.circle")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, metrics.rowInset)
    }

    private func resultLayout(width: CGFloat) -> (columns: [GridItem], cardWidth: CGFloat) {
        let spacing: CGFloat = 12
        let available = max(1, width - 2 * metrics.rowInset)
        let count = sizeClass == .compact ? 3 : max(3, Int(available / 145))
        let cardWidth = max(1, (available - CGFloat(count - 1) * spacing) / CGFloat(count))
        return (Array(repeating: GridItem(.fixed(cardWidth), spacing: spacing), count: count), cardWidth)
    }

    private func resultCard<Artwork: View>(title: String, action: @escaping () -> Void,
                                          @ViewBuilder artwork: () -> Artwork) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                artwork().accessibilityHidden(true)
                Text(verbatim: title).font(.caption.weight(.medium)).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: title))
    }

    private func shelf<Cards: View>(title: Text, subtitle: LocalizedStringKey, open: (() -> Void)?,
                                    @ViewBuilder cards: () -> Cards) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            MediaRowHeading(title: title, subtitle: subtitle, action: open).padding(.horizontal, metrics.rowInset)
            horizontal(cards: cards)
        }
    }

    private func horizontal<Cards: View>(@ViewBuilder cards: () -> Cards) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: metrics.itemSpacing, content: cards)
                .padding(.horizontal, metrics.rowInset)
        }
        .scrollIndicators(.hidden)
    }

    private func poster(_ item: JellyfinItem) -> URL? { dependencies.jellyfinImageService.posterURL(for: item) }
    private func select(_ item: JellyfinItem) {
        isEditing = false
        onSelectLibrary(item)
    }

    private func select(_ media: SeerrMedia) {
        isEditing = false
        onSelectCatalog(media)
    }

    private func open(_ section: MobileSearchLibrarySection) {
        isEditing = false
        onOpenLibrarySection(section)
    }

    private func expand(_ section: ExpandedSection) {
        isEditing = false
        expandedSection = section
    }

    private func reloadDiscovery() async {
        guard let profile = appState.profileKey else { return }
        async let library: Void = loadLibrary(profile)
        async let suggested: Void = loadWatchNext(profile, force: true)
        async let monthly: Void = loadPopularity(profile, force: true)
        if let identity = catalogIdentity { await loadCatalog(identity) }
        _ = await (library, suggested, monthly)
    }

    private func loadLibrary(_ profile: ProfileKey) async {
        isLoadingLibrary = true
        defer { if appState.profileKey == profile { isLoadingLibrary = false } }
        let service = dependencies.jellyfinLibraryService
        async let recent = try? service.getItems(userID: profile.userID,
            query: MobileSearchLibrarySection.newReleases.query(limit: MobileBrowse.posterPreviewLimit,
                                                                  includesDescription: true)).items
        async let genres = try? service.getGenreCatalogSource(userID: profile.userID)
        let recentItems = await recent
        guard !Task.isCancelled, appState.profileKey == profile else { return }
        if let recentItems { library.recent = recentItems }
        let genreItems = await genres
        guard !Task.isCancelled, appState.profileKey == profile else { return }
        if let genreItems {
            updateGenreCatalog(genreItems, profile: profile)
        }
        if recentItems != nil || genreItems != nil { loadedLibrary = profile }
    }

    @concurrent private static func cachedShelf(_ shelf: FilterCache.SearchShelf,
                                                identity: CacheIdentity) async -> FilterCache.SearchShelfEntry? {
        guard let entry = FilterCache.shared.searchShelf(shelf, identity: identity), entry.canDisplay() else { return nil }
        return entry
    }

    private func loadWatchNext(_ profile: ProfileKey, force: Bool = false) async {
        let client = dependencies.jellyfinClient
        let token = client.accessToken
        let isCurrent = { appState.profileKey == profile && client.accessToken == token }
        let identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
        if watchNext == nil {
            let cached = await Self.cachedShelf(.watchNext, identity: identity)
            guard !Task.isCancelled, isCurrent() else { return }
            watchNext = cached
        }
        if !force, watchNext?.isFresh(for: .watchNext) == true {
            isLoadingWatchNext = false
            return
        }

        isLoadingWatchNext = true
        defer { if !Task.isCancelled, isCurrent() { isLoadingWatchNext = false } }
        let query = MobileSearchLibrarySection.unwatched.query(limit: MobileBrowse.rankedPreviewLimit,
                                                               includesDescription: true)
        guard let items = try? await dependencies.jellyfinLibraryService.getItems(userID: profile.userID, query: query).items,
              !Task.isCancelled, isCurrent() else { return }
        let entry = FilterCache.SearchShelfEntry(fetchedAt: .now, items: items)
        watchNext = entry
        FilterCache.shared.setSearchShelf(entry, shelf: .watchNext, identity: identity)
    }

    private func updateGenreCatalog(_ input: GenreCatalogSource, profile: ProfileKey) {
        guard !Task.isCancelled, appState.profileKey == profile else { return }
        let identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
        library.genres = FilterCache.shared.prepareGenreCatalog(input, identity: identity)
        genresRefreshedAt = Date.now
    }

    private func loadCatalog(_ identity: CatalogIdentity) async {
        isLoadingCatalog = true
        defer { if catalogIdentity == identity { isLoadingCatalog = false } }
        let service = dependencies.seerrDiscoverService
        var upcoming: [MobileSearchPremiere] = []
        var seen = Set<String>()
        let startToday = Calendar.current.startOfDay(for: .now)
        var pageNumber = 1
        let limit = 30
        while upcoming.count < limit, !Task.isCancelled, catalogIdentity == identity {
            guard let page = try? await service.upcomingMovies(page: pageNumber) else { break }
            for media in page.results {
                guard let premiere = MobileSearchPremiere(media), premiere.date >= startToday,
                      seen.insert(premiere.id).inserted else { continue }
                upcoming.append(premiere)
            }
            guard pageNumber < page.totalPages, !page.results.isEmpty else { break }
            pageNumber += 1
        }
        guard !Task.isCancelled, catalogIdentity == identity else { return }
        self.upcoming = Array(upcoming.sorted { $0.date < $1.date }.prefix(limit))
        if !self.upcoming.isEmpty { loadedCatalog = identity }
    }

    private func loadPopularity(_ profile: ProfileKey, force: Bool = false) async {
        let client = dependencies.jellyfinClient
        let token = client.accessToken
        let isCurrent = { appState.profileKey == profile && client.accessToken == token }
        let identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
        if currentMonthly == nil {
            let cached = await Self.cachedShelf(.monthlyPopular, identity: identity)
            guard !Task.isCancelled, isCurrent() else { return }
            if let cached {
                monthly = MonthlyFeed(profile: profile, loadedAt: cached.fetchedAt, items: cached.items, unavailableMessage: nil)
            }
        }
        if !force, let snapshot = currentMonthly {
            let interval = snapshot.items == nil ? HomeViewModel.refreshStaleSeconds
                : FilterCache.SearchShelf.monthlyPopular.refreshInterval
            if Date.now.timeIntervalSince(snapshot.loadedAt) < interval { return }
        }
        let reporting = JellyfinPlaybackReporting(client: client)
        var items: [JellyfinItem]?
        var unavailableMessage: LocalizedStringKey?
        var invalidatesCache = false
        do {
            items = try await reporting.monthlyPopularTitles(for: profile, isCurrent: isCurrent)
        } catch is CancellationError {
            return
        } catch let error as APIError where error.isUnauthorized {
            unavailableMessage = "search.mobile.popular.administrator"
            invalidatesCache = true
        } catch let error as APIError where error.isNotFound {
            unavailableMessage = "search.mobile.popular.playbackReportingRequired"
            invalidatesCache = true
        } catch {
            if currentMonthly?.items != nil { return }
            unavailableMessage = "search.mobile.popular.unavailable"
        }
        guard !Task.isCancelled, isCurrent() else { return }
        let now = Date.now
        if let items {
            FilterCache.shared.setSearchShelf(.init(fetchedAt: now, items: items), shelf: .monthlyPopular, identity: identity)
        } else if invalidatesCache {
            FilterCache.shared.removeSearchShelf(.monthlyPopular, identity: identity)
        }
        monthly = MonthlyFeed(profile: profile, loadedAt: now, items: items, unavailableMessage: unavailableMessage)
    }
}

private struct MobileSearchPremiere: Identifiable {
    let media: SeerrMedia
    let date: Date
    var id: String { media.stableKey }

    init?(_ media: SeerrMedia) {
        guard media.mediaType == .movie, let raw = media.releaseDate, raw.count == 10,
              let date = try? Date(raw, strategy: .iso8601.year().month().day().dateSeparator(.dash)) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        guard let localDate = Calendar.current.date(from: DateComponents(
            year: components.year, month: components.month, day: components.day, hour: 12
        )) else { return nil }
        self.media = media
        self.date = localDate
    }
}

private struct MobileSearchPremiereCard: View {
    let premiere: MobileSearchPremiere
    let onSelect: (SeerrMedia) -> Void

    @Environment(\.dependencies) private var dependencies
    @Environment(\.locale) private var locale
    @ScaledMetric(relativeTo: .title) private var dateWidth = 44

    var body: some View {
        let date = premiere.date
        let media = premiere.media
        let format = Date.FormatStyle.dateTime.day().month(.wide).locale(locale)
        let dateLine = date.formatted(Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
                                     ? format : format.year())
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 0) {
                Text(date, format: .dateTime.month(.abbreviated).locale(locale))
                    .font(.caption2.weight(.semibold)).textCase(.uppercase).foregroundStyle(.tint)
                Text(date, format: .dateTime.day().locale(locale)).font(.title.bold().monospacedDigit())
            }
            .frame(width: dateWidth)
            .padding(.top, 4)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 7) {
                Button { onSelect(media) } label: {
                    Color.Theme.surfaceElevated.aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .overlay {
                            AsyncCachedImage(url: dependencies.seerrImageURLs.backdrop(path: media.backdropPath, size: .w780),
                                             fallbackURL: dependencies.seerrImageURLs.poster(path: media.posterPath, size: .w342)) { image in
                                image.resizable().scaledToFill()
                            } placeholder: { Color.Theme.surfaceElevated }
                        }
                        .overlay(alignment: .bottomLeading) {
                            Text(verbatim: media.displayTitle).font(.headline.bold()).foregroundStyle(.white).lineLimit(2)
                                .shadow(color: .black.opacity(0.82), radius: 2, y: 1)
                                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .clipShape(.rect(cornerRadius: 15))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Text("search.mobile.soon.inTheaters \(dateLine)").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct MobileSearchPremieresPage: View {
    let premieres: [MobileSearchPremiere]
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selection: SeerrMedia?

    var body: some View {
        MobileBrowsePage(title: Text("search.mobile.soon")) {
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(premieres) { premiere in
                    MobileSearchPremiereCard(premiere: premiere, onSelect: { selection = $0 })
                }
            }
            .padding(.horizontal, LayoutMetrics.current(sizeClass).rowInset)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
        .detailCover(item: $selection) { CatalogDetailView(media: $0) }
    }
}

private struct MobileSearchGenreGrid: View {
    let genres: [JellyfinGenre]
    let profile: ProfileKey
    let onSelect: (JellyfinGenre) -> Void

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let count = typeSize.isAccessibilitySize ? 1 : sizeClass == .compact ? 2 : 4
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 10), count: count), spacing: 10) {
            ForEach(Array(genres.enumerated()), id: \.element.id) { index, genre in
                MobileSearchGenreTile(genre: genre, profile: profile,
                                      color: Color(hue: Double(index % 11) / 11, saturation: 0.45, brightness: 0.41),
                                      onSelect: { onSelect(genre) })
                    .id(genre)
            }
        }
        .id(profile)
        .padding(.horizontal, LayoutMetrics.current(sizeClass).rowInset)
    }
}

private struct MobileSearchGenreTile: View {
    let genre: JellyfinGenre
    let profile: ProfileKey
    let color: Color
    let onSelect: () -> Void
    private let identity: CacheIdentity

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @State private var artwork: FilterCache.SearchGenreArtwork?
    @State private var isInViewport = false

    init(genre: JellyfinGenre, profile: ProfileKey, color: Color, onSelect: @escaping () -> Void) {
        self.genre = genre
        self.profile = profile
        self.color = color
        self.onSelect = onSelect
        identity = CacheIdentity(serverID: profile.serverID, userID: profile.userID)
        _artwork = State(initialValue: FilterCache.shared.searchGenreArtwork(for: genre, identity: identity))
    }

    var body: some View {
        let images = dependencies.jellyfinImageService
        let posters = artwork?.posters.compactMap { entry -> (primary: URL, fallback: URL?)? in
            guard let url = images.imageURL(itemID: entry.itemID, serverID: profile.serverID, imageType: entry.imageType,
                                            tag: entry.tag, maxWidth: ImageWidth.card) else { return nil }
            let fallback = entry.fallbackBackdropTag.flatMap {
                images.imageURL(itemID: entry.itemID, serverID: profile.serverID, imageType: .backdrop,
                                tag: $0, maxWidth: ImageWidth.card)
            }
            return (url, fallback)
        }
        MobileGenreTile(title: genre.name, color: color, fallbackArtwork: posters?.map(\.fallback) ?? [],
                        posters: posters?.map(\.primary), onSelect: onSelect)
            .onScrollVisibilityChange(threshold: 0.1) { isInViewport = $0 }
            .task(id: isInViewport ? appState.requestContentReload : nil) {
                guard isInViewport, appState.profileKey == profile, artwork?.isFresh() != true else { return }
                let cache = FilterCache.shared
                if let cached = cache.searchGenreArtwork(for: genre, identity: identity), cached.isFresh() {
                    artwork = cached
                    return
                }
                guard let posters = try? await selectArtwork(), !Task.isCancelled, appState.profileKey == profile else { return }
                artwork = cache.setSearchGenreArtwork(posters, for: genre, identity: identity)
            }
    }

    private func selectArtwork() async throws -> [GenreTilePick.Artwork] {
        let selection = MobileSearchLibrarySection.genre(genre).query(limit: 24)
        let ranked = LibrarySort(key: .rating, descending: true).applied(to: selection)
        let service = dependencies.jellyfinLibraryService

        func candidates(imageType: ImageType) async throws -> [JellyfinItem] {
            try Task.checkCancellation()
            var query = ranked
            query.fields = GenreTilePick.fields("Tags")
            query.enableTotalRecordCount = false
            query.imageTypes = [imageType]
            let items = try await service.getItems(userID: profile.userID, query: query).items
            guard !Task.isCancelled, appState.profileKey == profile else { throw CancellationError() }
            return items
        }

        let primary = try await candidates(imageType: .primary)
        let posters = GenreTilePick.searchArtwork(for: genre, primaryItems: primary)
        guard posters.count < 2 else { return posters }
        do {
            let backdrops = try await candidates(imageType: .backdrop)
            return GenreTilePick.searchArtwork(for: genre, primaryItems: primary, backdropItems: backdrops)
        } catch where !posters.isEmpty {
            return posters
        }
    }
}

private struct MobileSearchGenresPage: View {
    let genres: [JellyfinGenre]
    let profile: ProfileKey
    @State private var selection: JellyfinGenre?

    var body: some View {
        MobileBrowsePage(title: Text("search.mobile.genres")) {
            MobileSearchGenreGrid(genres: genres, profile: profile, onSelect: { selection = $0 })
        }
        .detailCover(item: $selection) { MobileSearchLibrarySection.genre($0).destination(profile: profile) }
    }
}
