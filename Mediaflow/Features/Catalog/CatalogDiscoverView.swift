import SwiftUI

struct CatalogDiscoverView: View {
    @Environment(\.dependencies) private var dependencies
    @Bindable var viewModel: CatalogViewModel
    var onSelect: (SeerrMedia) -> Void
    var onSelectFilter: (CatalogFilter) -> Void
    var isCovered = false
    var onOpenWatchlist: (() -> Void)? = nil

    var onOpenRequests: (() -> Void)? = nil
    #if os(tvOS)
    var onOpenDirectory: ((TVCatalogDirectory) -> Void)? = nil
    var onOpenPreview: ((TVCatalogSelection) -> Void)? = nil
    var onOpenSearch: (() -> Void)? = nil
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    private var metrics: LayoutMetrics { LayoutMetrics.current(sizeClass) }
    private var leadingInset: CGFloat { metrics.rowLeading(shellPaysLeading: shellPaysLeading) }
    #endif

    var body: some View {
        #if os(tvOS)
        televisionDiscover
        #else
        let rows = [viewModel.trending, viewModel.popularMovies, viewModel.popularTV,
                    viewModel.upcomingMovies, viewModel.upcomingTV]
        let hasTitles = rows.contains { !$0.items.isEmpty }
        Group {
            if viewModel.isLoadingDiscover && !hasTitles {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = viewModel.errorMessage, !hasTitles {
                errorState(message: error)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 40) {
                        if !viewModel.trending.items.isEmpty {
                            SeerrHorizontalMediaRow(
                                title: "catalog.section.trending",
                                items: viewModel.trending.items,
                                isLoadingMore: viewModel.trending.isLoading,
                                onItemSelected: onSelect,
                                onNeedsMore: {
                                    Task { await viewModel.loadMore(row: .trending) }
                                },
                                onOpenSection: { onSelectFilter(.browse(.trending)) }
                            )
                        }
                        if let onOpenRequests, dependencies.seerrQueue.hasContent {
                            QueueShelf(viewModel: viewModel, open: onOpenRequests, select: onSelect)
                        }
                        if !viewModel.upcomingMovies.items.isEmpty {
                            SeerrHorizontalMediaRow(
                                title: "catalog.section.upcomingMovies",
                                items: viewModel.upcomingMovies.items,
                                isLoadingMore: viewModel.upcomingMovies.isLoading,
                                onItemSelected: onSelect,
                                onNeedsMore: {
                                    Task { await viewModel.loadMore(row: .upcomingMovies) }
                                },
                                onOpenSection: { onSelectFilter(.browse(.upcomingMovies)) },
                                showsReleaseDetails: true
                            )
                        } else if viewModel.upcomingLoadFailures.contains(.upcomingMovies) {
                            desktopUpcomingFailure(.upcomingMovies)
                        }
                        if !viewModel.upcomingTV.items.isEmpty {
                            SeerrHorizontalMediaRow(
                                title: "catalog.section.upcomingShows",
                                items: viewModel.upcomingTV.items,
                                isLoadingMore: viewModel.upcomingTV.isLoading,
                                onItemSelected: onSelect,
                                onNeedsMore: {
                                    Task { await viewModel.loadMore(row: .upcomingTV) }
                                },
                                onOpenSection: { onSelectFilter(.browse(.upcomingTV)) },
                                showsReleaseDetails: true
                            )
                        } else if viewModel.upcomingLoadFailures.contains(.upcomingTV) {
                            desktopUpcomingFailure(.upcomingTV)
                        }
                        if !viewModel.popularMovies.items.isEmpty {
                            SeerrHorizontalMediaRow(
                                title: "catalog.section.popularMovies",
                                items: viewModel.popularMovies.items,
                                isLoadingMore: viewModel.popularMovies.isLoading,
                                onItemSelected: onSelect,
                                onNeedsMore: {
                                    Task { await viewModel.loadMore(row: .movies) }
                                },
                                onOpenSection: { onSelectFilter(.browse(.popularMovies)) }
                            )
                        }
                        if !viewModel.popularTV.items.isEmpty {
                            SeerrHorizontalMediaRow(
                                title: "catalog.section.popularShows",
                                items: viewModel.popularTV.items,
                                isLoadingMore: viewModel.popularTV.isLoading,
                                onItemSelected: onSelect,
                                onNeedsMore: {
                                    Task { await viewModel.loadMore(row: .tv) }
                                },
                                onOpenSection: { onSelectFilter(.browse(.popularTV)) }
                            )
                        }
                        if !viewModel.movieGenres.isEmpty {
                            CatalogGenreRow(
                                titleKey: "catalog.section.movieGenres",
                                genres: viewModel.movieGenres,
                                kind: .movie,
                                onSelect: onSelectFilter
                            )
                        }
                        if !viewModel.tvGenres.isEmpty {
                            CatalogGenreRow(
                                titleKey: "catalog.section.tvGenres",
                                genres: viewModel.tvGenres,
                                kind: .tv,
                                onSelect: onSelectFilter
                            )
                        }
                        // Networks row drops tiles whose first page is known-empty. hidden*IDs are computed once per load in the VM; reading FilterCache here was ~41 sync disk reads + JSON decodes per body render.
                        let visibleNetworks = CatalogProviders.networks.filter {
                            !viewModel.hiddenNetworkIDs.contains($0.id)
                        }
                        if !visibleNetworks.isEmpty {
                            CatalogProviderRow(
                                titleKey: "catalog.section.networks",
                                providers: visibleNetworks,
                                onSelect: { onSelectFilter($0.catalogFilter(isStudio: false)) },
                                backdropFor: { provider in
                                    dependencies.seerrImageURLs.backdrop(
                                        path: viewModel.networkBackdrops[provider.id],
                                        size: .covering(ImageWidth.wideCard))
                                },
                                imageURLs: dependencies.seerrImageURLs
                            )
                        }
                        let visibleStudios = CatalogProviders.studios.filter {
                            !viewModel.hiddenStudioIDs.contains($0.id)
                        }
                        if !visibleStudios.isEmpty {
                            CatalogProviderRow(
                                titleKey: "catalog.section.studios",
                                providers: visibleStudios,
                                onSelect: { onSelectFilter($0.catalogFilter(isStudio: true)) },
                                backdropFor: { provider in
                                    dependencies.seerrImageURLs.backdrop(
                                        path: viewModel.studioBackdrops[provider.id],
                                        size: .covering(ImageWidth.wideCard))
                                },
                                imageURLs: dependencies.seerrImageURLs
                            )
                        }
                    }
                    .padding(.vertical, 40)
                }
                .drivesShellBar()
            }
        }
        #endif
    }

    #if os(tvOS)
    @ViewBuilder
    private var televisionDiscover: some View {
        let sections = viewModel.mobileSections
        let trending = sections[.trending] ?? []
        if sections.isEmpty, viewModel.watchlist.isEmpty, viewModel.myRequests.isEmpty, !dependencies.seerrQueue.hasContent,
           !viewModel.finishedFirstDiscover || viewModel.isLoadingDiscover {
            MobileLoadingGrid(rows: 2)
                .padding(.leading, leadingInset)
                .padding(.trailing, metrics.rowInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .overlay(alignment: .topTrailing) {
                    TVCatalogHeaderActions(onSearch: onOpenSearch).padding(.trailing, metrics.rowInset)
                }
        } else if let error = viewModel.errorMessage, sections.values.allSatisfy(\.isEmpty),
                  viewModel.watchlist.isEmpty, viewModel.myRequests.isEmpty, !dependencies.seerrQueue.hasContent {
            errorState(message: error)
                .overlay(alignment: .topTrailing) {
                    TVCatalogHeaderActions(onSearch: onOpenSearch).padding(.trailing, metrics.rowInset)
                }
        } else {
            GeometryReader { geometry in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 34) {
                        if !trending.isEmpty {
                            TVCatalogCarousel(items: Array(trending.prefix(8)), viewModel: viewModel,
                                              isCovered: isCovered,
                                              viewportHeight: geometry.size.height + geometry.safeAreaInsets.top
                                                  + geometry.safeAreaInsets.bottom,
                                              onSelect: onSelect)
                        } else {
                            VStack(alignment: .leading, spacing: 14) {
                                Text("tab.catalog").font(.largeTitle.bold())
                                    .accessibilityAddTraits(.isHeader)
                                if let error = viewModel.errorMessage, !viewModel.isLoadingDiscover {
                                    Text(error).font(.subheadline).foregroundStyle(.secondary)
                                    Button("home.retry") { Task { await viewModel.loadMobileDiscover() } }
                                        .buttonStyle(.glass)
                                        .tint(.primary)
                                }
                            }
                            .padding(.leading, leadingInset)
                            .padding(.trailing, metrics.rowInset)
                        }
                        watchlistPreview
                        televisionRow(.trending, subtitle: "catalog.mobile.trending.subtitle", showsRanks: true)
                        recentRequests
                        televisionProviders(isStudio: true)
                        televisionRow(.hiddenGems, subtitle: "catalog.mobile.hiddenGems.subtitle", showsRatings: true)
                        televisionGenres(isMovie: true)
                        televisionRow(.upcomingMovies, subtitle: "catalog.mobile.upcomingMovies.subtitle")
                        televisionProviders(isStudio: false)
                        televisionRow(.audienceFavoritesTV, subtitle: "catalog.mobile.audienceFavoritesTV.subtitle", showsRanks: true)
                        televisionGenres(isMovie: false)
                        televisionRow(.upcomingTV, subtitle: "catalog.mobile.upcomingTV.subtitle")
                    }
                    .padding(.bottom, 30)
                }
                .scrollClipDisabled()
                .scrollIndicators(.hidden)
                .tint(.primary)
                .drivesShellBar()
            }
            .overlay(alignment: .topTrailing) {
                TVCatalogHeaderActions(onSearch: onOpenSearch).padding(.top, 14).padding(.trailing, 24)
            }
        }
    }

    @ViewBuilder
    private var watchlistPreview: some View {
        if let onOpenWatchlist {
            let items = viewModel.watchlist.prefix(MobileBrowse.posterPreviewLimit)
            VStack(alignment: .leading, spacing: 12) {
                MediaRowHeading(title: Text("catalog.mobile.watchlist"), subtitle: "catalog.mobile.watchlist.subtitle",
                                action: onOpenWatchlist)
                    .accessibilityIdentifier("catalog.mobile.watchlist")
                    .padding(.leading, leadingInset)
                    .padding(.trailing, metrics.rowInset)
                if items.isEmpty {
                    if viewModel.watchlistIsReady || viewModel.watchlistLoadError != nil {
                        emptyShelf(viewModel.watchlistLoadError == nil ? "catalog.mobile.watchlist.empty"
                                   : "catalog.mobile.watchlist.unavailable")
                    }
                } else {
                    RowScrollView(leading: leadingInset, trailing: metrics.rowInset,
                                  vertical: metrics.rowVerticalPadding) {
                        LazyHStack(spacing: metrics.itemSpacing) {
                            ForEach(items, id: \.stableKey) { media in
                                SeerrSavedCard(media: media, viewModel: viewModel, onSelect: onSelect)
                            }
                        }
                    }
                    .focusSectionCompat()
                }
            }
        }
    }

    @ViewBuilder
    private var recentRequests: some View {
        if let onOpenRequests, dependencies.seerrQueue.hasContent {
            QueueShelf(viewModel: viewModel, open: onOpenRequests, select: onSelect)
        } else if let onOpenRequests {
            let requests = viewModel.myRequests.lazy.filter { $0.media?.tmdbId != nil }
                .prefix(MobileBrowse.posterPreviewLimit)
            VStack(alignment: .leading, spacing: 12) {
                MediaRowHeading(title: Text("catalog.mobile.requests"), subtitle: "catalog.mobile.requests.subtitle",
                                action: onOpenRequests)
                    .accessibilityIdentifier("catalog.mobile.requests")
                    .padding(.leading, leadingInset)
                    .padding(.trailing, metrics.rowInset)
                if requests.isEmpty {
                    if !viewModel.isLoadingRequests {
                        emptyShelf(viewModel.myRequestsError == nil ? "catalog.empty.noRequests"
                                   : "catalog.mobile.requests.unavailable")
                    }
                } else {
                    RowScrollView(leading: leadingInset, trailing: metrics.rowInset,
                                  vertical: metrics.rowVerticalPadding) {
                        LazyHStack(spacing: metrics.itemSpacing) {
                            ForEach(Array(requests)) { request in
                                televisionRequestPreview(request)
                            }
                        }
                    }
                    .focusSectionCompat()
                }
            }
        }
    }

    @ViewBuilder
    private func televisionRequestPreview(_ request: SeerrRequest) -> some View {
        if let id = request.media?.tmdbId {
            let title = viewModel.title(for: request) ?? String(localized: "catalog.request.loadingTitle")
            let media = SeerrMedia.stub(tmdbID: id, mediaType: request.type, title: title)
            let poster = viewModel.posterURL(for: request, using: dependencies.seerrImageURLs)
            MobileCatalogPoster(media: media, width: metrics.posterSize.width, poster: poster, onSelect: onSelect)
        }
    }

    private func emptyShelf(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 22)
            .padding(.vertical, 15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.06), in: .rect(cornerRadius: 16))
            .padding(.leading, leadingInset)
            .padding(.trailing, metrics.rowInset)
    }

    @ViewBuilder
    private func televisionRow(_ section: CatalogBrowseSection, subtitle: LocalizedStringKey,
                               showsRanks: Bool = false, showsRatings: Bool = false) -> some View {
        let openSection = { onSelectFilter(.browse(section)) }
        if let items = viewModel.mobileSections[section], !items.isEmpty {
            let select: (SeerrMedia) -> Void = { media in
                if let onOpenPreview,
                   let selection = TVCatalogSelection(filter: .browse(section), items: items, selected: media) {
                    onOpenPreview(selection)
                } else {
                    onSelect(media)
                }
            }
            if showsRanks {
                MobileRankedPosterShelf(title: Text(section.title), subtitle: subtitle, isShown: !isCovered,
                                        onOpenSection: openSection) { width, animated in
                    ForEach(Array(items.prefix(MobileBrowse.rankedPreviewLimit).enumerated()), id: \.element.stableKey) { index, media in
                        MobileRankedPosterCard(rank: index + 1, title: media.displayTitle, width: width,
                                               animated: animated, onSelect: { select(media) }) {
                            SeerrMediaCard(media: media, presentation: .artworkOnly, artworkWidth: width)
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    MediaRowHeading(title: Text(section.title), subtitle: subtitle, action: openSection)
                        .padding(.leading, leadingInset)
                        .padding(.trailing, metrics.rowInset)
                    RowScrollView(leading: leadingInset, trailing: metrics.rowInset, vertical: metrics.rowVerticalPadding) {
                        LazyHStack(spacing: metrics.itemSpacing) {
                            ForEach(items.prefix(MobileBrowse.posterPreviewLimit), id: \.stableKey) { media in
                                MobileCatalogPoster(media: media, width: metrics.posterSize.width,
                                                   showsRating: showsRatings, showsReleaseDetails: section.isUpcoming,
                                                   onSelect: select)
                            }
                        }
                    }
                    .focusSectionCompat()
                }
            }
        } else if section.isUpcoming {
            CatalogUpcomingPlaceholder(section: section, subtitle: subtitle, viewModel: viewModel, onOpen: openSection)
        }
    }

    @ViewBuilder
    private func televisionGenres(isMovie: Bool) -> some View {
        let genres = isMovie ? viewModel.movieGenres : viewModel.tvGenres
        if !genres.isEmpty {
            MobileCatalogGenreGrid(genres: genres, isMovie: isMovie, posterPaths: viewModel.genrePosters(for:),
                                   onSelect: onSelectFilter,
                                   onOpenSection: { onOpenDirectory?(.genres(isMovie: isMovie)) })
        }
    }

    @ViewBuilder
    private func televisionProviders(isStudio: Bool) -> some View {
        let providers = viewModel.mobileProviders(isStudio: isStudio)
        if !providers.isEmpty {
            let backdrops = isStudio ? viewModel.studioBackdrops : viewModel.networkBackdrops
            CatalogProviderRow(
                titleKey: TVCatalogDirectory.providers(isStudio: isStudio).title,
                providers: Array(providers.prefix(isStudio ? MobileBrowse.widePreviewLimit : MobileBrowse.posterPreviewLimit)),
                onSelect: { onSelectFilter(TVCatalogDirectory.providerFilter($0, isStudio: isStudio)) },
                backdropFor: { dependencies.seerrImageURLs.backdrop(path: backdrops[$0.id], size: .w780) },
                subtitle: isStudio ? "catalog.mobile.studios.subtitle" : "catalog.mobile.networks.subtitle",
                usesPortraitArtwork: !isStudio,
                imageURLs: dependencies.seerrImageURLs,
                onOpenSection: { onOpenDirectory?(.providers(isStudio: isStudio)) }
            )
        }
    }
    #endif

    #if !os(tvOS)
    private func desktopUpcomingFailure(_ section: CatalogBrowseSection) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                Text(section.title).font(.title2.bold())
                Text("error.unexpected").foregroundStyle(.secondary)
            }
            Spacer()
            Button("home.retry") { Task { await viewModel.refreshUpcomingSection(section) } }
                .buttonStyle(.glass)
                .tint(.primary)
                .disabled(viewModel.isLoadingUpcoming(section))
        }
        .padding(.horizontal)
    }
    #endif

    private func errorState(message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                Task {
                    #if os(tvOS)
                    await viewModel.loadMobileDiscover()
                    #else
                    await viewModel.loadDiscover()
                    #endif
                }
            } label: {
                Text("home.retry")
                    .font(.body)
                    .padding(.horizontal, 32)
                    .padding(.vertical, 12)
            }
            .buttonStyle(SettingsTileButtonStyle())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }
}

#if os(tvOS)
/// Make the carousel a snapshot of the visible row or filtered grid. TMDB IDs
/// alone are ambiguous in Trending, where series and movies share the same feed.
struct TVCatalogSelection: Identifiable {
    let items: [SeerrMedia]
    let selected: SeerrMedia
    var id: String { selected.stableKey }

    init?(filter: CatalogFilter, items: [SeerrMedia], selected: SeerrMedia) {
        guard case .browse(let section) = filter, section == .trending || section.isUpcoming,
              selected.mediaType == .movie || selected.mediaType == .tv else { return nil }
        self.selected = selected
        self.items = items.filter { $0.mediaType == .movie || $0.mediaType == .tv }
    }
}

struct TVCatalogPreview {
    let key: String
    let profile: ProfileKey
    var movie: SeerrMovieDetail?
    var series: SeerrTVDetail?
    var libraryItem: JellyfinItem?

    func matches(_ media: SeerrMedia, profile: ProfileKey?) -> Bool {
        key == media.stableKey && self.profile == profile
    }

    func linkedID(for media: SeerrMedia) -> String? {
        movie?.mediaInfo?.jellyfinMediaId ?? series?.mediaInfo?.jellyfinMediaId ?? media.mediaInfo?.jellyfinMediaId
    }

    func accepts(_ item: JellyfinItem, for media: SeerrMedia) -> Bool {
        guard key == media.stableKey, !item.isVirtual,
              item.type == (media.mediaType == .movie ? .movie : .series),
              item.type != .movie || item.mediaSources?.isEmpty == false else { return false }
        // A direct Seerr link can lack a provider ID. A title search must have
        // an exact ID match, and a conflicting ID always rules a candidate out.
        if let tmdb = item.tmdbID { return tmdb == media.id }
        return !item.id.isEmpty && item.id == linkedID(for: media)
    }

    var certification: String? {
        let region = Locale.current.region?.identifier ?? "US"
        return movie?.certification(region: region) ?? series?.certification(region: region)
    }
}

extension SeerrMedia {
    func previewArtwork(using images: SeerrImageURL, details: TVCatalogPreview?) -> TVPosterArtwork {
        // The carousel also renders its neighbours. Only the matching card
        // can use the detail response, even when a film and series share an ID.
        let detail = details?.key == stableKey ? details : nil
        let backdrop = images.backdrop(path: detail?.movie?.backdropPath ?? detail?.series?.backdropPath, size: .w1280)
        let poster = images.poster(path: detail?.movie?.posterPath ?? detail?.series?.posterPath, size: .w780)
        return TVPosterArtwork(backdrop: backdrop ?? images.backdrop(path: backdropPath, size: .w1280),
                               poster: poster ?? images.poster(path: posterPath, size: .w780))
    }
}

extension EnvironmentValues {
    @Entry var tvCatalogPreview: TVCatalogPreview? = nil
}

struct TVCatalogPosterPage: View {
    let catalog: CatalogViewModel?
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pages: TVPosterPages<SeerrMedia>
    @State private var preview: TVCatalogPreview?
    private let isBanner: Bool
    private let covered: Bool

    init(selection: TVCatalogSelection, catalog: CatalogViewModel?, isBanner: Bool = false, covered: Bool = false) {
        self.isBanner = isBanner
        self.covered = covered
        self.catalog = catalog
        _pages = State(initialValue: TVPosterPages(items: selection.items, selected: selection.selected, key: \.stableKey))
    }

    private var current: TVCatalogPreview? {
        guard let media = pages.current, let preview, preview.matches(media, profile: appState.profileKey) else { return nil }
        return preview
    }

    var body: some View {
        TVPosterCarousel(pages: $pages, title: \.displayTitle, artwork: artwork,
                         trailerSource: current?.libraryItem, canOpen: { _ in appState.isSeerrConnected },
                         playTitle: nil, isBanner: isBanner, covered: covered) { media in
            summary(media)
        } credits: { _ in
            let cast = current?.movie?.credits?.cast ?? current?.series?.credits?.cast ?? []
            TVPosterCredits(actors: cast.prefix(3).map(\.name))
        } watchlist: { media in
            if let catalog, catalog.watchlistIsReady {
                let saved = catalog.watchlist.contains(media)
                TVHeroActionButton(symbol: saved ? "star.fill" : "star",
                                   title: saved ? "catalog.mobile.watchlist.remove" : "catalog.mobile.watchlist.add",
                                   symbolColor: saved ? .yellow : nil) {
                    Task { await catalog.toggleWatchlist(media) }
                }
                .accessibilityIdentifier("catalog.preview.watchlist")
                .accessibilityAddTraits(saved ? .isSelected : [])
            }
        } detail: { media, _ in
            CatalogDetailView(media: media, opensLibraryDetail: true)
                .environment(\.tvCatalogPreview, current)
        }
        .task(id: pages.current?.stableKey) { await loadPreview() }
        .background {
            if let catalog { Color.clear.seerrWatchlistAlert(catalog, isActive: true) }
        }
    }

    private func artwork(_ media: SeerrMedia) -> TVPosterArtwork {
        media.previewArtwork(using: dependencies.seerrImageURLs, details: current)
    }

    private func summary(_ media: SeerrMedia) -> some View {
        let movie = current?.movie
        let series = current?.series
        let available = (media.mediaType == .movie ? catalog?.movieGenres : catalog?.tvGenres) ?? []
        let genres = (movie?.genres ?? series?.genres)?.map(\.name)
            ?? (media.genreIds ?? []).compactMap { id in available.first { $0.id == id }?.displayName }
        let overview = movie?.overview ?? series?.overview ?? media.overview
        return TVPosterSummary(isMovie: media.mediaType == .movie, genres: GenreFilter.displayNames(genres),
                               certification: current?.certification) {
            Text(verbatim: media.displayTitle)
        } synopsis: {
            if let overview, !overview.isEmpty { Text(verbatim: overview) }
        } metadata: {
            SeerrMetadataRow(rating: movie?.voteAverage ?? series?.voteAverage ?? media.voteAverage,
                             runtimeMinutes: movie?.runtime ?? series?.episodeRunTime?.first(where: { $0 > 0 }),
                             year: movie?.displayYear ?? series?.displayYear ?? media.displayYear, certification: nil)
        }
    }

    private func loadPreview() async {
        guard let media = pages.current, let profile = appState.profileKey, current?.libraryItem == nil else { return }
        // Never fan out detail, cast and trailer lookups for the whole grid.
        try? await Task.sleep(for: .milliseconds(260))
        func isCurrent() -> Bool {
            !Task.isCancelled && pages.current == media && appState.profileKey == profile && appState.isSeerrConnected
        }
        guard isCurrent() else { return }
        var result = current ?? TVCatalogPreview(key: media.stableKey, profile: profile)
        if current == nil {
            let service = dependencies.seerrMediaService
            if media.mediaType == .movie {
                result.movie = try? await service.movieDetail(tmdbID: media.id)
            } else {
                result.series = try? await service.tvDetail(tmdbID: media.id)
            }
            guard isCurrent() else { return }
            preview = result
        }

        guard !reduceMotion, dependencies.devicePreferences.showCarouselTrailers,
              let session = dependencies.sessionRegistry.resolve(serverID: profile.serverID),
              session.userID == profile.userID else { return }
        let service = session.itemService
        let id: String
        if let linked = result.linkedID(for: media), !linked.isEmpty {
            id = linked
        } else {
            // Seerr can lag behind Jellyfin. Use a bounded title search only;
            // scrolling through posters must never enumerate the entire library.
            let title = media.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let type: ItemType = media.mediaType == .movie ? .movie : .series
            guard !title.isEmpty, let match = try? await service.findByProviderIDs(
                userID: profile.userID, tmdbID: media.id, tvdbID: nil, imdbID: nil,
                includeItemTypes: [type], searchTerm: title
            ), isCurrent(), match.type == type, match.tmdbID == media.id else { return }
            id = match.id
        }
        guard let item = try? await service.getItemDetail(userID: profile.userID, itemID: id),
              isCurrent(), session.userID == profile.userID, result.accepts(item, for: media) else { return }
        result.libraryItem = item.stamped(serverID: profile.serverID)
        preview = result
    }
}

enum TVCatalogDirectory: Hashable {
    case genres(isMovie: Bool), providers(isStudio: Bool)

    var title: LocalizedStringKey {
        switch self {
        case .genres(let isMovie): MobileCatalogGenreGrid.title(isMovie: isMovie)
        case .providers(let isStudio): isStudio ? "catalog.mobile.studios" : "catalog.mobile.networks"
        }
    }

    static func providerFilter(_ provider: CatalogProvider, isStudio: Bool) -> CatalogFilter {
        // Search can offer a regional streaming service. This directory
        // specifically opens the network whose shows supplied the artwork.
        isStudio ? .movieStudio(id: provider.id, name: provider.name)
                 : .tvNetwork(id: provider.id, name: provider.name)
    }
}

struct TVCatalogDirectoryPage: View {
    let directory: TVCatalogDirectory
    let viewModel: CatalogViewModel

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @State private var selectedFilter: CatalogFilter?
    @State private var browsing = CatalogBrowseState()
    @FocusState private var searchFocused: Bool

    var body: some View {
        let search = browsing.showsSearch ? $browsing.searchText : nil
        let action = MobileBrowseAction.control(AnyView(CatalogBrowseControls(state: $browsing, sortKeys: [.title])))
        Group {
            switch directory {
            case .genres(let isMovie):
                let genres = browsing.directoryEntries(isMovie ? viewModel.movieGenres : viewModel.tvGenres, named: \.displayName)
                MobileBrowsePage(title: Text(directory.title), search: search, action: action, searchFocus: $searchFocused) {
                    if genres.isEmpty && !browsing.query.isEmpty {
                        ContentUnavailableView.search(text: browsing.query)
                    } else {
                        MobileCatalogGenreGrid(genres: genres, isMovie: isMovie, posterPaths: viewModel.genrePosters(for:),
                                               onSelect: { selectedFilter = $0 }, preservesInputOrder: browsing.options.sort != nil)
                    }
                }
            case .providers(let isStudio):
                let backdrops = isStudio ? viewModel.studioBackdrops : viewModel.networkBackdrops
                let urls = dependencies.seerrImageURLs
                let providers = browsing.directoryEntries(viewModel.mobileProviders(isStudio: isStudio), named: \.name)
                MobileHomeArtworkGrid(title: Text(directory.title), style: isStudio ? .landscape : .poster,
                                      columnCount: isStudio ? 4 : nil, search: search,
                                      emptyQuery: providers.isEmpty && !browsing.query.isEmpty ? browsing.query : nil,
                                      action: action, searchFocus: $searchFocused) { size in
                    ForEach(providers) { provider in
                        ProviderTile(title: provider.name, backdropURL: urls.backdrop(path: backdrops[provider.id], size: .w780),
                                     logoURL: urls.duotoneLogo(path: provider.logoPath), usesPortraitArtwork: !isStudio,
                                     artworkSize: size) {
                            selectedFilter = TVCatalogDirectory.providerFilter(provider, isStudio: isStudio)
                        }
                    }
                }
            }
        }
        .navigationDestination(item: $selectedFilter) { filter in
            CatalogFilteredGridView(filter: filter, cacheIdentity: appState.cacheIdentity)
                .hidesShellTabBar()
                .themedNavigationDestination()
        }
    }
}

private struct TVCatalogCarousel: View {
    let items: [SeerrMedia]
    let viewModel: CatalogViewModel
    let isCovered: Bool
    let viewportHeight: CGFloat
    let onSelect: (SeerrMedia) -> Void

    @Environment(\.dependencies) private var dependencies
    @Environment(\.shellPageIsShown) private var isShown
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @Environment(\.focusShellTab) private var focusShellTab
    @Environment(\.shellPageFocusRequest) private var pageFocusRequest
    @FocusState private var focused: Control?
    @State private var currentKey: String?
    @State private var isVisible = false
    @State private var dwellSpent: TimeInterval = 0
    @State private var dwellStarted: Date?

    private enum Control: Hashable { case open, save, next }
    private static let dwell: TimeInterval = 8

    private var index: Int { items.firstIndex { $0.stableKey == currentKey } ?? 0 }

    private var rotates: Bool {
        focused == nil && isShown && isVisible && !isCovered && !reducesMotion && scenePhase == .active
            && items.count > 1
    }

    var body: some View {
        if items.indices.contains(index) {
            let media = items[index]
            TVHeroBanner(viewportHeight: viewportHeight) {
                ZStack {
                    artwork(for: media)
                        .id(media.stableKey)
                        .transition(.opacity)
                }
            } details: {
                VStack(alignment: .leading, spacing: 14) {
                    TVHeroText(overview: media.overview) {
                        Text(verbatim: media.displayTitle)
                            .accessibilityIdentifier("catalog.hero.title")
                            .accessibilityAddTraits(.isHeader)
                    } facts: {
                        metadata(for: media)
                    }
                    .id(media.stableKey)
                    .transition(.opacity)
                    actions(for: media)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .focusSection()
                }
            } pager: {
                TVHeroPager(count: items.count, index: index, isTiming: rotates && dwellStarted != nil,
                            progress: dwellProgress(at:))
            }
            .focusSection()
            .onScrollVisibilityChange(threshold: 0.5) { isVisible = $0 }
            .onChange(of: pageFocusRequest) { _, _ in
                // A vertical move out of the tab strip should always enter Details,
                // even if Save or Next was the last focused carousel control.
                deferOnMain {
                    guard isShown, !isCovered else { return }
                    focused = .open
                }
            }
            .task(id: rotates ? media.stableKey : nil) {
                guard rotates else {
                    pauseDwell()
                    return
                }
                dwellStarted = .now
                try? await Task.sleep(for: .seconds(max(0, Self.dwell - dwellSpent)))
                guard !Task.isCancelled else { return }
                advance()
            }
            .task(id: items.map(\.stableKey)) {
                let backdrops = items.compactMap { artworkURLs(for: $0).primary }
                await ImageCache.prefetch(backdrops, auth: .snapshot(dependencies.sessionRegistry))
            }
            .onChange(of: items.map(\.stableKey)) { _, keys in
                if let currentKey, !keys.contains(currentKey) {
                    self.currentKey = nil
                    dwellSpent = 0
                    dwellStarted = nil
                }
            }
            .onDisappear {
                isVisible = false
                pauseDwell()
            }
        }
    }

    private func actions(for media: SeerrMedia) -> some View {
        HStack(spacing: TVHeroActionButton.spacing) {
            GlassActionButton(title: "detail.moreDetails", systemImage: "info.circle", isProminent: true,
                              usesNeutralFill: true, artworkGlass: .play) { onSelect(media) }
                .accessibilityIdentifier("catalog.hero.details")
                .focused($focused, equals: .open)
            if viewModel.watchlistIsReady {
                let saved = viewModel.watchlist.contains(media)
                TVHeroActionButton(symbol: saved ? "star.fill" : "star",
                                   title: saved ? "catalog.mobile.watchlist.remove" : "catalog.mobile.watchlist.add",
                                   symbolColor: saved ? .yellow : nil) {
                    Task { await viewModel.toggleWatchlist(media) }
                }
                .accessibilityIdentifier("catalog.hero.watchlist")
                .accessibilityAddTraits(saved ? .isSelected : [])
                .focused($focused, equals: .save)
                .focusSuppressed(focused == nil)
            }
            if items.count > 1 {
                TVHeroActionButton(symbol: "chevron.forward", title: "home.hero.next", action: advance)
                    .accessibilityIdentifier("catalog.hero.next")
                    .focused($focused, equals: .next)
                    .focusSuppressed(focused == nil)
            }
        }
        .onFocusMoveUp(focusShellTab)
    }

    private func artworkURLs(for media: SeerrMedia) -> (primary: URL?, fallback: URL?) {
        let backdrop = dependencies.seerrImageURLs.backdrop(path: media.backdropPath, size: .w1280)
        let poster = dependencies.seerrImageURLs.poster(path: media.posterPath, size: .w780)
        return (backdrop ?? poster, backdrop == nil ? nil : poster)
    }

    private func artwork(for media: SeerrMedia) -> some View {
        let urls = artworkURLs(for: media)
        return GeometryReader { proxy in
            AsyncCachedImage(url: urls.primary, fallbackURL: urls.fallback) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Color.Theme.surface
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
    }

    private func metadata(for media: SeerrMedia) -> some View {
        let available = media.mediaType == .movie ? viewModel.movieGenres : viewModel.tvGenres
        let genres = (media.genreIds ?? []).compactMap { id in available.first { $0.id == id }?.displayName }
        let facts = ([media.displayYear].compactMap { $0 } + genres.prefix(2)).joined(separator: " · ")
        return HStack(spacing: 8) {
            Text(media.mediaType == .movie ? "catalog.mobile.movie" : "catalog.mobile.series")
            if !facts.isEmpty { Text(verbatim: "· \(facts)").lineLimit(1) }
            if let rating = media.voteAverage, rating > 0 {
                Label {
                    Text(rating, format: .number.precision(.fractionLength(1)))
                } icon: {
                    Image(systemName: "star.fill").foregroundStyle(.yellow)
                }
            }
        }
    }

    private func advance() {
        guard items.count > 1 else { return }
        dwellStarted = nil
        dwellSpent = 0
        let next = items[(index + 1) % items.count]
        withAnimation(reducesMotion ? nil : .easeInOut(duration: 0.6)) { currentKey = next.stableKey }
    }

    private func pauseDwell() {
        guard let dwellStarted else { return }
        dwellSpent += Date.now.timeIntervalSince(dwellStarted)
        self.dwellStarted = nil
    }

    private func dwellProgress(at date: Date) -> CGFloat {
        let elapsed = dwellStarted.map { date.timeIntervalSince($0) } ?? 0
        return CGFloat(min(1, (dwellSpent + elapsed) / Self.dwell))
    }
}

#endif

#if os(tvOS) || os(macOS)
struct CatalogWatchlistPage: View {
    let viewModel: CatalogViewModel

    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selectedMedia: SeerrMedia?
    @State private var browsing = CatalogBrowseState()
    @FocusState private var searchFocused: Bool

    var body: some View {
        let items = browsing.options.ordered(viewModel.watchlist.filter { browsing.options.includes($0, matching: browsing.query) })
        return page(items)
            .catalogCover(item: $selectedMedia) { media in
                #if os(tvOS)
                CatalogDetailView(media: media, opensLibraryDetail: true)
                #else
                CatalogDetailView(media: media)
                #endif
            }
            .seerrWatchlistAlert(viewModel, isActive: selectedMedia == nil)
    }

    private func page(_ items: [SeerrMedia]) -> some View {
        #if os(tvOS)
        let isLoading = viewModel.watchlist.isEmpty && viewModel.watchlistLoadError == nil
            && (!viewModel.watchlistIsReady || viewModel.isLoadingWatchlist)
        return MobileHomeArtworkGrid(
            title: Text("catalog.mobile.watchlist"), style: .poster,
            search: browsing.showsSearch ? $browsing.searchText : nil,
            action: .control(AnyView(CatalogBrowseControls(state: $browsing, sortKeys: [.title], showsMediaType: true))),
            searchFocus: $searchFocused, emptyContent: items.isEmpty ? AnyView(emptyState) : nil, isLoading: isLoading
        ) { size in
            ForEach(items, id: \.stableKey) { media in
                SeerrSavedCard(media: media, viewModel: viewModel, onSelect: { selectedMedia = $0 }, width: size.width)
            }
        }
        #else
        let metrics = LayoutMetrics.current(sizeClass)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("catalog.mobile.watchlist").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                CatalogBrowseControls(state: $browsing, sortKeys: [.title], showsMediaType: true)
            }
            .padding(.horizontal, metrics.gridInset)
            .padding(.top, 36)
            if browsing.showsSearch {
                TextField("tab.search", text: $browsing.searchText)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                    .task { searchFocused = true }
                    .frame(maxWidth: 480)
                    .padding(.horizontal, metrics.gridInset)
            }
            if !items.isEmpty {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: metrics.posterSize.width),
                                                  spacing: metrics.gridSpacing)], spacing: metrics.gridSpacing) {
                        ForEach(items, id: \.stableKey) { media in
                            SeerrSavedCard(media: media, viewModel: viewModel, onSelect: { selectedMedia = $0 })
                        }
                    }
                    .padding(.horizontal, metrics.gridInset)
                    .padding(.vertical, 36)
                }
                .drivesShellBar()
            } else {
                emptyState
            }
        }
        #endif
    }

    @ViewBuilder private var emptyState: some View {
        if !viewModel.watchlist.isEmpty && !browsing.query.isEmpty {
            ContentUnavailableView.search(text: browsing.query)
        } else if !viewModel.watchlist.isEmpty && browsing.options.narrowsResults {
            ContentUnavailableView("library.filter.noMatch", systemImage: "line.3.horizontal.decrease")
        } else if let error = viewModel.watchlistLoadError {
            VStack(spacing: 18) {
                ContentUnavailableView { Label("catalog.mobile.watchlist.unavailable", systemImage: "star") }
                    description: { Text(verbatim: error) }
                Button("home.retry") { Task { await viewModel.loadWatchlist() } }
                    .buttonStyle(.glass)
                    .tint(.primary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !viewModel.watchlistIsReady || viewModel.isLoadingWatchlist {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("catalog.mobile.watchlist.empty", systemImage: "star")
        }
    }
}

extension View {
    func seerrWatchlistAlert(_ viewModel: CatalogViewModel, isActive: Bool) -> some View {
        alert("catalog.mobile.watchlist", isPresented: Binding(
            get: { isActive && viewModel.watchlistChangeError != nil },
            set: { if !$0 { viewModel.watchlistChangeError = nil } }
        )) {
            Button("common.done", role: .cancel) { viewModel.watchlistChangeError = nil }
        } message: {
            Text(viewModel.watchlistChangeError ?? "")
        }
    }
}

private struct SeerrSavedCard: View {
    let media: SeerrMedia
    let viewModel: CatalogViewModel
    let onSelect: (SeerrMedia) -> Void
    var width: CGFloat? = nil

    @Environment(\.dependencies) private var dependencies
    @State private var fallbackPosterPath: String?

    var body: some View {
        let poster = dependencies.seerrImageURLs.poster(path: fallbackPosterPath, size: .covering(ImageWidth.card))
        FocusableCard(opensMenuOnHold: true, action: { onSelect(media) }, exposesButtonSemantics: true) { isFocused in
            #if os(tvOS)
            SeerrMediaCard(media: media, isFocused: isFocused, posterURL: poster,
                           presentation: .artworkOnly, artworkWidth: width)
            #else
            SeerrMediaCard(media: media, isFocused: isFocused, posterURL: poster)
            #endif
        }
        .contextMenu {
            Button("catalog.mobile.watchlist.remove", systemImage: "star.slash") {
                Task { await viewModel.toggleWatchlist(media) }
            }
        }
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
#endif

#if os(iOS) || os(tvOS)
struct CatalogUpcomingPlaceholder: View {
    let section: CatalogBrowseSection
    let subtitle: LocalizedStringKey
    let viewModel: CatalogViewModel
    let onOpen: () -> Void

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        let leading = metrics.rowLeading(shellPaysLeading: shellPaysLeading)
        let message: LocalizedStringKey? = if viewModel.isLoadingUpcoming(section) {
            nil
        } else if viewModel.upcomingLoadFailures.contains(section) {
            "error.unexpected"
        } else if viewModel.mobileSections[section] != nil {
            "search.empty.noResults"
        } else {
            nil
        }
        VStack(alignment: .leading, spacing: 10) {
            MobileHomeEmptyRow(title: "", subtitle: subtitle, message: message, onOpenSection: onOpen,
                               verbatimTitle: String(localized: section.title), noticeAction: message.map { _ in
                .init(title: "home.retry") { Task { await viewModel.refreshUpcomingSection(section) } }
            })
            if message == nil {
                RowScrollView(leading: leading, trailing: metrics.rowInset, vertical: metrics.rowVerticalPadding) {
                    HStack(spacing: metrics.itemSpacing) {
                        ForEach(0..<6) { _ in
                            MobileLoadingArtwork()
                                .frame(width: metrics.posterSize.width, height: metrics.posterSize.height)
                                .clipShape(.rect(cornerRadius: MediaCardPresentation.artworkOnly.cornerRadius(for: .poster)))
                        }
                    }
                }
                .scrollDisabled(true)
                .accessibilityHidden(true)
                .transition(.opacity)
            }
        }
    }
}

struct MobileCatalogPoster: View {
    let media: SeerrMedia
    let width: CGFloat
    var poster: URL? = nil
    var showsRating = false
    var showsReleaseDetails = false
    let onSelect: (SeerrMedia) -> Void

    var body: some View {
        #if os(tvOS)
        FocusableCard(action: { onSelect(media) }, exposesButtonSemantics: true) { isFocused in
            artwork(isFocused: isFocused)
        }
        .accessibilityLabel(Text(verbatim: media.displayTitle))
        #else
        Button { onSelect(media) } label: { artwork(isFocused: false) }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: media.displayTitle))
        #endif
    }

    private func artwork(isFocused: Bool) -> some View {
        SeerrMediaCard(media: media, isFocused: isFocused, posterURL: poster, presentation: .artworkOnly,
                       artworkWidth: width, showsReleaseDetails: showsReleaseDetails)
            .overlay(alignment: .bottomLeading) {
                if showsRating, let rating = media.voteAverage, rating > 0 {
                    Text(rating, format: .number.precision(.fractionLength(1)))
                        .font(.title2.bold().monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(9)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.linearGradient(colors: [.clear, .black.opacity(0.85)],
                                                    startPoint: .top, endPoint: .bottom))
                        .clipShape(.rect(cornerRadius: MediaCardPresentation.artworkOnly.cornerRadius(for: .poster)))
                        .accessibilityHidden(true)
                }
            }
    }
}
#endif
