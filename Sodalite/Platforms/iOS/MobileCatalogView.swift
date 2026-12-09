import SwiftUI

struct MobileCatalogView: View {
    @Environment(\.dependencies) private var dependencies
    @Bindable var viewModel: CatalogViewModel
    let profileControls: MobileTabProfileControls?
    let onSelect: (SeerrMedia) -> Void
    let onSelectFilter: (CatalogFilter) -> Void

    @Environment(\.appState) private var appState
    @Environment(\.shellPageIsShown) private var isShown
    @Environment(\.detailCoverStack) private var coverStack
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .largeTitle) private var headingHeight = 48
    @State private var requestRevision = 0
    @State private var destination: Destination?

    private enum Destination: Hashable {
        case requests, watchlist, movieGenres, tvGenres, networks, studios
    }

    private var metrics: LayoutMetrics { LayoutMetrics.current(sizeClass) }
    private var isUncovered: Bool { isShown && coverStack?.isPushed != true }
    private var posterWidth: CGFloat { metrics.posterSize.width }
    private var isLoadingHero: Bool {
        viewModel.mobileSections[.trending] == nil && viewModel.errorMessage == nil
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 30) {
                    hero(topInset: geometry.safeAreaInsets.top, viewport: geometry.size)
                        .mobileLoadingTransition(isLoadingHero)
                        .overlay(alignment: .topTrailing) {
                            profileControls.padding(.top, geometry.safeAreaInsets.top)
                        }
                    watchlistRow
                    browseRow(.trending, subtitle: "catalog.mobile.trending.subtitle", ranked: true)
                    recentRequests
                    providerRow(isStudio: true)
                    browseRow(.hiddenGems, subtitle: "catalog.mobile.hiddenGems.subtitle", showsRating: true)
                    genreGrid(isMovie: true)
                    upcomingRow(.upcomingMovies, subtitle: "catalog.mobile.upcomingMovies.subtitle")
                    providerRow(isStudio: false)
                    browseRow(.audienceFavoritesTV, subtitle: "catalog.mobile.audienceFavoritesTV.subtitle", ranked: true)
                    genreGrid(isMovie: false)
                    upcomingRow(.upcomingTV, subtitle: "catalog.mobile.upcomingTV.subtitle")
                }
                .padding(.bottom, 28)
            }
            .scrollEdgeEffectHidden(true, for: .top)
            .ignoresSafeArea(.container, edges: .top)
            .refreshable { await refresh() }
        }
        .drivesShellBar()
        .task(id: requestRevision) {
            guard requestRevision > 0, let userID = appState.activeSeerrUser?.id else { return }
            await viewModel.loadMyRequests(userID: userID)
        }
        .onReceive(NotificationCenter.default.publisher(for: .seerrRequestsDidChange)) { _ in
            requestRevision &+= 1
        }
        .navigationDestination(item: $destination) { page in
            Group {
                switch page {
                case .watchlist:
                    MobileCatalogWatchlist(viewModel: viewModel)
                case .requests:
                    CatalogMyRequestsView(viewModel: viewModel, showsArtworkGrid: true, offersAdministrativeQueue: true)
                case .movieGenres, .tvGenres:
                    MobileCatalogGenresPage(viewModel: viewModel, isMovie: page == .movieGenres)
                case .networks, .studios:
                    MobileCatalogProvidersPage(viewModel: viewModel, isStudio: page == .studios)
                }
            }
            .detailCoverPush(hidesTabBar: false)
        }
        .catalogWatchlistAlert(viewModel, isActive: destination == nil)
    }

    @ViewBuilder
    private func hero(topInset: CGFloat, viewport: CGSize) -> some View {
        let items = Array((viewModel.mobileSections[.trending] ?? []).prefix(MobileCatalogCarousel.slideLimit))
        if !items.isEmpty {
            MobileCatalogCarousel(
                items: items, topInset: topInset, viewport: viewport, genres: genres(for:),
                isSaved: { viewModel.watchlist.contains($0) },
                canSave: { viewModel.watchlistIsReady && !viewModel.isLoadingWatchlist
                    && !viewModel.changingWatchlistKeys.contains($0.stableKey) },
                onSelect: onSelect, onSave: { media in
                    Task { await viewModel.toggleWatchlist(media) }
                }
            )
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Text("tab.catalog")
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                if let error = viewModel.errorMessage {
                    Text(error).font(.subheadline).foregroundStyle(.secondary)
                    Button("home.retry") { Task { await refresh() } }
                        .buttonStyle(.glass)
                        .tint(.primary)
                } else if isLoadingHero {
                    MobileLoadingGrid(rows: 1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: headingHeight, alignment: .leading)
            .padding(.horizontal, metrics.rowInset)
            .padding(.top, topInset + 8)
        }
    }

    private func genres(for media: SeerrMedia) -> [String] {
        let available = media.mediaType == .movie ? viewModel.movieGenres : viewModel.tvGenres
        return (media.genreIds ?? []).compactMap { id in available.first { $0.id == id }?.displayName }
    }

    private func upcomingRow(_ section: CatalogBrowseSection, subtitle: LocalizedStringKey) -> some View {
        let isLoading = viewModel.mobileSections[section] == nil && !viewModel.mobileUpcomingLoadFailures.contains(section)
        return browseRow(section, subtitle: subtitle).mobileLoadingTransition(isLoading)
    }

    @ViewBuilder
    private func browseRow(_ section: CatalogBrowseSection, subtitle: LocalizedStringKey,
                           ranked: Bool = false, showsRating: Bool = false) -> some View {
        let open = { onSelectFilter(.browse(section)) }
        if let items = viewModel.mobileSections[section], !items.isEmpty {
            let items = Array(items.prefix(ranked ? MobileBrowse.rankedPreviewLimit : MobileBrowse.posterPreviewLimit))
            if ranked {
                MobileRankedPosterShelf(title: Text(section.title), subtitle: subtitle, isShown: isUncovered,
                                        onOpenSection: open) { width, animated in
                    ForEach(Array(items.enumerated()), id: \.element.stableKey) { index, media in
                        MobileRankedPosterCard(rank: index + 1, title: media.displayTitle, width: width,
                                               animated: animated, onSelect: { onSelect(media) }) {
                            SeerrMediaCard(media: media, presentation: .artworkOnly, artworkWidth: width)
                        }
                    }
                }
            } else {
                MobileCatalogShelf(title: Text(section.title), subtitle: subtitle, onOpen: open) {
                    ForEach(items, id: \.stableKey) { media in
                        MobileCatalogPoster(media: media, width: posterWidth, showsRating: showsRating,
                                            showsReleaseDetails: section.isUpcoming, onSelect: onSelect)
                    }
                }
            }
        } else if section.isUpcoming {
            CatalogUpcomingPlaceholder(section: section, subtitle: subtitle, viewModel: viewModel, onOpen: open)
        }
    }

    @ViewBuilder
    private var watchlistRow: some View {
        if viewModel.watchlist.isEmpty {
            MobileHomeEmptyRow(
                title: "catalog.mobile.watchlist", subtitle: "catalog.mobile.watchlist.subtitle",
                message: viewModel.watchlistLoadError != nil ? "catalog.mobile.watchlist.unavailable"
                    : viewModel.watchlistIsReady ? "catalog.mobile.watchlist.empty" : nil,
                onOpenSection: { destination = .watchlist }
            )
        } else {
            MobileCatalogShelf(title: Text("catalog.mobile.watchlist"), subtitle: "catalog.mobile.watchlist.subtitle",
                               onOpen: { destination = .watchlist }) {
                ForEach(viewModel.watchlist.prefix(MobileBrowse.posterPreviewLimit), id: \.stableKey) { media in
                    MobileCatalogSavedPoster(media: media, width: posterWidth, onSelect: onSelect)
                }
            }
        }
    }

    @ViewBuilder
    private var recentRequests: some View {
        let requests = Array(viewModel.myRequests.lazy.filter { $0.media?.tmdbId != nil }
            .prefix(MobileBrowse.posterPreviewLimit))
        if requests.isEmpty {
            MobileHomeEmptyRow(
                title: "catalog.mobile.requests", subtitle: "catalog.mobile.requests.subtitle",
                message: viewModel.isLoadingRequests ? nil
                    : viewModel.myRequestsError != nil ? "catalog.mobile.requests.unavailable" : "catalog.empty.noRequests",
                onOpenSection: { destination = .requests }
            )
        } else {
            MobileCatalogShelf(title: Text("catalog.mobile.requests"), subtitle: "catalog.mobile.requests.subtitle",
                               onOpen: { destination = .requests }) {
                ForEach(requests) { request in
                    if let id = request.media?.tmdbId {
                        let title = viewModel.title(for: request) ?? String(localized: "catalog.request.loadingTitle")
                        let media = SeerrMedia.stub(tmdbID: id, mediaType: request.type, title: title)
                        MobileCatalogPoster(media: media, width: posterWidth,
                                            poster: viewModel.posterURL(for: request, using: dependencies.seerrImageURLs),
                                            onSelect: onSelect)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func genreGrid(isMovie: Bool) -> some View {
        let genres = isMovie ? viewModel.movieGenres : viewModel.tvGenres
        if !genres.isEmpty {
            MobileCatalogGenreGrid(genres: genres, isMovie: isMovie,
                                   posterPaths: viewModel.genrePosters(for:), onSelect: onSelectFilter,
                                   onOpenSection: { destination = isMovie ? .movieGenres : .tvGenres })
        }
    }

    @ViewBuilder
    private func providerRow(isStudio: Bool) -> some View {
        let backdrops = isStudio ? viewModel.studioBackdrops : viewModel.networkBackdrops
        let available = viewModel.mobileProviders(isStudio: isStudio)
        if !available.isEmpty {
            CatalogProviderRow(
                titleKey: MobileCatalogProvidersPage.title(isStudio: isStudio),
                providers: Array(available.prefix(isStudio ? MobileBrowse.widePreviewLimit : MobileBrowse.posterPreviewLimit)),
                onSelect: { provider in
                    onSelectFilter(MobileCatalogProvidersPage.filter(for: provider, isStudio: isStudio))
                },
                backdropFor: { dependencies.seerrImageURLs.backdrop(path: backdrops[$0.id], size: .w780) },
                subtitle: isStudio ? "catalog.mobile.studios.subtitle" : "catalog.mobile.networks.subtitle",
                usesPortraitArtwork: !isStudio,
                imageURLs: dependencies.seerrImageURLs,
                onOpenSection: { destination = isStudio ? .studios : .networks }
            )
        }
    }

    private func refresh() async {
        await viewModel.refreshMobileCatalog(userID: appState.activeSeerrUser?.id)
    }
}

private struct MobileCatalogGenresPage: View {
    let viewModel: CatalogViewModel
    let isMovie: Bool

    @Environment(\.appState) private var appState
    @State private var selectedGenre: CatalogFilter?
    @State private var browsing = CatalogBrowseState()
    @FocusState private var searchFocused: Bool

    var body: some View {
        let genres = browsing.directoryEntries(isMovie ? viewModel.movieGenres : viewModel.tvGenres, named: \.displayName)
        MobileBrowsePage(title: Text(MobileCatalogGenreGrid.title(isMovie: isMovie)),
                         search: browsing.showsSearch ? $browsing.searchText : nil,
                         action: .control(AnyView(CatalogBrowseControls(state: $browsing, sortKeys: [.title]))),
                         searchFocus: $searchFocused) {
            if genres.isEmpty && !browsing.query.isEmpty {
                ContentUnavailableView.search(text: browsing.query)
            } else {
                MobileCatalogGenreGrid(genres: genres, isMovie: isMovie, posterPaths: viewModel.genrePosters(for:),
                                       onSelect: { selectedGenre = $0 }, preservesInputOrder: browsing.options.sort != nil)
            }
        }
        .navigationDestination(item: $selectedGenre) { filter in
            CatalogFilteredGridView(filter: filter, cacheIdentity: appState.cacheIdentity)
                .detailCoverPush(hidesTabBar: false)
        }
    }
}

private struct MobileCatalogProvidersPage: View {
    let viewModel: CatalogViewModel
    let isStudio: Bool

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @State private var selection: CatalogFilter?
    @State private var browsing = CatalogBrowseState()
    @FocusState private var searchFocused: Bool

    static func title(isStudio: Bool) -> LocalizedStringKey {
        isStudio ? "catalog.mobile.studios" : "catalog.mobile.networks"
    }

    static func filter(for provider: CatalogProvider, isStudio: Bool) -> CatalogFilter {
        isStudio ? .movieStudio(id: provider.id, name: provider.name) : .tvNetwork(id: provider.id, name: provider.name)
    }

    var body: some View {
        let backdrops = isStudio ? viewModel.studioBackdrops : viewModel.networkBackdrops
        let urls = dependencies.seerrImageURLs
        let providers = browsing.directoryEntries(viewModel.mobileProviders(isStudio: isStudio), named: \.name)
        MobileHomeArtworkGrid(title: Text(Self.title(isStudio: isStudio)), style: isStudio ? .landscape : .poster,
                              columnCount: isStudio ? 2 : nil,
                              search: browsing.showsSearch ? $browsing.searchText : nil,
                              emptyQuery: providers.isEmpty && !browsing.query.isEmpty ? browsing.query : nil,
                              action: .control(AnyView(CatalogBrowseControls(state: $browsing, sortKeys: [.title]))),
                              searchFocus: $searchFocused) { size in
            ForEach(providers) { provider in
                ProviderTile(title: provider.name, backdropURL: urls.backdrop(path: backdrops[provider.id], size: .w780),
                             logoURL: urls.duotoneLogo(path: provider.logoPath), usesPortraitArtwork: !isStudio,
                             artworkSize: size) {
                    selection = Self.filter(for: provider, isStudio: isStudio)
                }
            }
        }
        .navigationDestination(item: $selection) { filter in
            CatalogFilteredGridView(filter: filter, cacheIdentity: appState.cacheIdentity)
                .detailCoverPush(hidesTabBar: false)
        }
    }
}

private struct MobileCatalogShelf<Cards: View>: View {
    let title: Text
    let subtitle: LocalizedStringKey
    let onOpen: () -> Void
    @ViewBuilder let cards: () -> Cards

    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        VStack(alignment: .leading, spacing: 10) {
            MediaRowHeading(title: title, subtitle: subtitle, action: onOpen)
                .padding(.horizontal, metrics.rowInset)
            ScrollView(.horizontal) {
                LazyHStack(spacing: metrics.itemSpacing, content: cards)
                    .padding(.horizontal, metrics.rowInset)
            }
            .scrollIndicators(.hidden)
        }
    }
}

private struct MobileCatalogSavedPoster: View {
    let media: SeerrMedia
    let width: CGFloat
    let onSelect: (SeerrMedia) -> Void
    @Environment(\.dependencies) private var dependencies
    @State private var fallbackPosterPath: String?

    var body: some View {
        let poster = dependencies.seerrImageURLs.poster(path: fallbackPosterPath, size: .covering(ImageWidth.card))
        MobileCatalogPoster(media: media, width: width, poster: poster, onSelect: onSelect)
            .task(id: media.stableKey) {
                guard media.posterPath == nil, fallbackPosterPath == nil else { return }
                let service = dependencies.seerrMediaService
                fallbackPosterPath = if media.mediaType == .movie {
                    try? await service.movieDetail(tmdbID: media.id).posterPath
                } else {
                    try? await service.tvDetail(tmdbID: media.id).posterPath
                }
            }
    }
}

private struct MobileCatalogWatchlist: View {
    let viewModel: CatalogViewModel
    @State private var selectedMedia: SeerrMedia?
    @State private var browsing = CatalogBrowseState()
    @FocusState private var searchFocused: Bool

    var body: some View {
        let isLoading = viewModel.watchlist.isEmpty && viewModel.watchlistLoadError == nil && viewModel.isLoadingWatchlist
        let items = browsing.options.ordered(viewModel.watchlist.filter { browsing.options.includes($0, matching: browsing.query) })
        MobileHomeArtworkGrid(title: Text("catalog.mobile.watchlist"), style: .poster,
                              search: browsing.showsSearch ? $browsing.searchText : nil,
                              emptyQuery: items.isEmpty && !browsing.query.isEmpty && !viewModel.watchlist.isEmpty
                                ? browsing.query : nil,
                              action: .control(AnyView(CatalogBrowseControls(state: $browsing, sortKeys: [.title], showsMediaType: true))),
                              searchFocus: $searchFocused, emptyContent: items.isEmpty ? AnyView(emptyState) : nil,
                              isLoading: isLoading) { size in
            ForEach(items, id: \.stableKey) { media in
                MobileCatalogSavedPoster(media: media, width: size.width, onSelect: { selectedMedia = $0 })
                    .contextMenu {
                        Button {
                            Task { await viewModel.toggleWatchlist(media) }
                        } label: {
                            Label("catalog.mobile.watchlist.remove", systemImage: "star.slash")
                        }
                    }
            }
        }
        .detailCover(item: $selectedMedia) { CatalogDetailView(media: $0) }
        .catalogWatchlistAlert(viewModel)
    }

    @ViewBuilder
    private var emptyState: some View {
        if let error = viewModel.watchlistLoadError {
            ContentUnavailableView {
                Label("catalog.mobile.watchlist.unavailable", systemImage: "star")
            } description: {
                Text(error)
            } actions: {
                Button("home.retry") { Task { await viewModel.loadWatchlist() } }
            }
        } else if browsing.narrowsResults && !viewModel.watchlist.isEmpty {
            ContentUnavailableView("library.filter.noMatch", systemImage: "line.3.horizontal.decrease")
        } else {
            ContentUnavailableView("catalog.mobile.watchlist.empty", systemImage: "star")
        }
    }
}

private extension View {
    func catalogWatchlistAlert(_ viewModel: CatalogViewModel, isActive: Bool = true) -> some View {
        alert("catalog.mobile.watchlist", isPresented: Binding(
            get: { isActive && viewModel.watchlistChangeError != nil },
            set: { if !$0 { viewModel.watchlistChangeError = nil } }
        )) {
            Button("common.ok", role: .cancel) {}
        } message: {
            Text(viewModel.watchlistChangeError ?? "")
        }
    }
}
