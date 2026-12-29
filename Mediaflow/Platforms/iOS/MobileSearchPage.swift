import SwiftUI

struct MobileSearchPage: View {
    @Bindable var viewModel: SearchViewModel
    @Binding var isEditing: Bool
    let makeCastMember: (PersonSearchHit) -> CastMember
    let onSelectLibrary: (JellyfinItem) -> Void
    let onSelectCatalog: (SeerrMedia) -> Void
    let onSelectPerson: (PersonRoute) -> Void
    let onSelectProvider: (CatalogProvider, Bool) -> Void
    let onOpenLibrarySection: (MobileSearchLibrarySection) -> Void

    @Environment(\.appState) private var appState
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.shellPageIsShown) private var isShown
    @Environment(\.detailCoverStack) private var coverStack
    @Environment(\.scenePhase) private var scenePhase
    @State private var library = LibraryFeed()
    @State private var watchNext: FilterCache.SearchShelfEntry?
    @State private var premiereFeed: MobileSearchPremiere.Feed?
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
        let userID: Int?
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
        return CatalogIdentity(profile: profile, server: server, userID: appState.activeSeerrUser?.id)
    }

    private var upcoming: MobileSearchPremiere.Feed? {
        guard let catalogIdentity, loadedCatalog == catalogIdentity else { return nil }
        return premiereFeed
    }

    private var hasDiscoveryContent: Bool {
        !suggestionsItems.isEmpty || !library.recent.isEmpty || !library.genres.isEmpty
            || upcoming?.showsShelf == true || !(currentMonthly?.items?.isEmpty ?? true)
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
        .task(id: isShown && scenePhase == .active ? catalogIdentity : nil) {
            guard let identity = catalogIdentity else {
                premiereFeed = nil
                loadedCatalog = nil
                isLoadingCatalog = false
                return
            }
            guard isShown, scenePhase == .active else { return }
            if let upcoming, Calendar.current.isDateInToday(upcoming.fetchedAt) { return }
            premiereFeed = nil
            loadedCatalog = nil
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
            if upcoming?.showsShelf == true { premieres }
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
        MobileSearchPremieresShelf(premieres: upcoming?.preview ?? [], columnCount: premiereColumnCount,
                                   onOpenSection: { expand(.premieres) }) { premiere in
            switch premiere.source {
            case .movie(let media): select(media)
            case .episode(_, let series): select(series)
            }
        }
    }

    private var premiereColumnCount: Int {
        UIDevice.current.userInterfaceIdiom == .pad && sizeClass == .regular ? 2 : 1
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
        MobileSearchGenreShelf(genres: library.genres, profile: profile, onOpenSection: { expand(.genres) },
                               onSelect: { open(.genre($0)) })
    }

    @ViewBuilder
    private func expandedPage(_ section: ExpandedSection) -> some View {
        switch section {
        case .premieres:
            MobileSearchPremieresPage(currentFeed: { upcoming }, columnCount: premiereColumnCount)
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
            let offersRequests = catalogIdentity != nil
            let catalogHits = offersRequests ? SeerrLibraryDedupe.removing(viewModel.seerrResults, matching: libraryHits) : []
            let tab = viewModel.resultsTab(hasLibrary: !libraryHits.isEmpty, hasRequests: !catalogHits.isEmpty,
                                           offersRequests: offersRequests)
            VStack(alignment: .leading, spacing: 16) {
                if offersRequests {
                    SearchResultsTabs(selection: tab, select: selectResultsTab)
                        .padding(.horizontal, metrics.rowInset)
                        .contentShape(Rectangle())
                        .simultaneousGesture(resultsSwipe(from: tab))
                }
                resultsGrid(width: width, tab: tab, offersRequests: offersRequests,
                            libraryHits: tab == .library ? libraryHits : [],
                            catalogHits: tab == .requests ? catalogHits : [],
                            matchingGenres: tab == .library ? library.genres.filter { $0.matchesSearch(query) } : [])
            }
        }
    }

    private func selectResultsTab(_ tab: SearchResultsTab) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
            viewModel.selectedResultsTab = tab
        }
    }

    private func resultsSwipe(from current: SearchResultsTab) -> some Gesture {
        DragGesture(minimumDistance: 20).onEnded { value in
            let target = current.swiping(horizontal: value.translation.width, vertical: value.translation.height,
                                         rightToLeft: layoutDirection == .rightToLeft)
            if target != current { selectResultsTab(target) }
        }
    }

    private func resultsGrid(width: CGFloat, tab: SearchResultsTab, offersRequests: Bool,
                             libraryHits: [JellyfinItem], catalogHits: [SeerrMedia],
                             matchingGenres: [JellyfinGenre]) -> some View {
        let layout = resultLayout(width: width)
        let cardWidth = layout.cardWidth
        return VStack(alignment: .leading, spacing: 16) {
            SearchResultsContent(sections: viewModel.sections, onSelectProvider: { provider, isStudio in
                isEditing = false
                onSelectProvider(provider, isStudio)
            }) {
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
                    .padding(.horizontal, metrics.rowInset)
                }
                // Keep horizontal scrolling of people, genres and providers independent of tab changes.
                VStack(spacing: 0) {
                    if !libraryHits.isEmpty || !catalogHits.isEmpty {
                        LazyVGrid(columns: layout.columns, spacing: 15) {
                            ForEach(libraryHits, id: \.originKey) { item in
                                resultCard(title: item.name, action: { select(item) }) {
                                    MediaCard(item: item, imageURL: poster(item), presentation: .artworkOnly,
                                              artworkSize: CGSize(width: cardWidth, height: cardWidth * 1.5))
                                }
                                .mediaContextMenu(for: item, open: select)
                            }
                            ForEach(catalogHits, id: \.stableKey) { media in
                                let status = media.mediaInfo?.displayStatus ?? .unknown
                                resultCard(title: media.displayTitle, action: { select(media) }) {
                                    SeerrMediaCard(media: media, presentation: .artworkWithBadges, artworkWidth: cardWidth)
                                }
                                .accessibilityValue(Text(LocalizedStringKey(status.localizationKey)), isEnabled: status != .unknown)
                            }
                        }
                        .padding(.horizontal, metrics.rowInset)
                    } else if viewModel.isSearching {
                        MobileLoadingGrid(columns: layout.columns, rowSpacing: 15, reservesCaptionSpace: true)
                            .padding(.horizontal, metrics.rowInset)
                    } else if let message = viewModel.errorMessage {
                        ContentUnavailableView { Label("tab.search", systemImage: "wifi.exclamationmark") } description: { Text(message) }
                    } else if !viewModel.sections.hasOtherResults && matchingGenres.isEmpty {
                        ContentUnavailableView.search(text: query)
                    }
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .simultaneousGesture(resultsSwipe(from: tab), isEnabled: offersRequests)
            } people: {
                MediaCastRow(title: "search.section.people", members: viewModel.peopleResults.map(makeCastMember)) { member in
                    isEditing = false
                    onSelectPerson(PersonRoute(member: member))
                }
            }
        }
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
        VStack(alignment: .leading, spacing: 6) {
            artwork().accessibilityHidden(true)
            Text(verbatim: title).font(.caption.weight(.medium)).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        // A swipe may start and finish inside one poster. Only a tap should open it.
        .onTapGesture(perform: action)
        .accessibilityRepresentation {
            Button(action: action) { Text(verbatim: title) }
        }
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
        .scrollClipDisabled()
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
        let premieres = await MobileSearchPremiere.upcoming(using: dependencies, profile: identity.profile) {
            catalogIdentity == identity
        }
        guard !Task.isCancelled, catalogIdentity == identity else { return }
        premiereFeed = premieres
        if premieres.showsShelf { loadedCatalog = identity }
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
            items = try await reporting.monthlyPopularTitles(for: profile,
                isAdministrator: appState.activeUser?.policy?.isAdministrator == true, isCurrent: isCurrent)
        } catch is CancellationError {
            return
        } catch let error as APIError where error.isUnauthorized || error.isNotFound {
            unavailableMessage = error.isNotFound ? "search.mobile.popular.pluginRequired" : "search.mobile.popular.unavailable"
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
