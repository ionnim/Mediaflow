import SwiftUI

struct CatalogDiscoverView: View {
    @Environment(\.dependencies) private var dependencies
    @Bindable var viewModel: CatalogViewModel
    var onSelect: (SeerrMedia) -> Void
    var onSelectFilter: (CatalogFilter) -> Void
    var isCovered = false
    var onOpenWatchlist: (() -> Void)? = nil

    #if os(tvOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    private var metrics: LayoutMetrics { LayoutMetrics.current(sizeClass) }
    private var leadingInset: CGFloat { metrics.rowLeading(shellPaysLeading: shellPaysLeading) }
    #endif

    var body: some View {
        #if os(tvOS)
        televisionDiscover
        #else
        Group {
            if viewModel.isLoadingDiscover && viewModel.trending.items.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = viewModel.errorMessage, viewModel.trending.items.isEmpty {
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
                                }
                            )
                        }
                        if !viewModel.upcomingMovies.items.isEmpty {
                            SeerrHorizontalMediaRow(
                                title: "catalog.section.upcomingMovies",
                                items: viewModel.upcomingMovies.items,
                                isLoadingMore: viewModel.upcomingMovies.isLoading,
                                onItemSelected: onSelect,
                                onNeedsMore: {
                                    Task { await viewModel.loadMore(row: .upcomingMovies) }
                                }
                            )
                        }
                        if !viewModel.upcomingTV.items.isEmpty {
                            SeerrHorizontalMediaRow(
                                title: "catalog.section.upcomingShows",
                                items: viewModel.upcomingTV.items,
                                isLoadingMore: viewModel.upcomingTV.isLoading,
                                onItemSelected: onSelect,
                                onNeedsMore: {
                                    Task { await viewModel.loadMore(row: .upcomingTV) }
                                }
                            )
                        }
                        if !viewModel.popularMovies.items.isEmpty {
                            SeerrHorizontalMediaRow(
                                title: "catalog.section.popularMovies",
                                items: viewModel.popularMovies.items,
                                isLoadingMore: viewModel.popularMovies.isLoading,
                                onItemSelected: onSelect,
                                onNeedsMore: {
                                    Task { await viewModel.loadMore(row: .movies) }
                                }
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
                                }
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
                        let region = Locale.current.region?.identifier ?? "US"
                        let visibleNetworks = CatalogProviders.networks.filter {
                            !viewModel.hiddenNetworkIDs.contains($0.id)
                        }
                        if !visibleNetworks.isEmpty {
                            CatalogProviderRow(
                                titleKey: "catalog.section.networks",
                                providers: visibleNetworks,
                                onSelect: { provider in
                                    // Prefer the watch-providers filter (movies + tv) when the streamer has a TMDB id; fall back to TV-only network endpoint for broadcast networks (ABC, NBC, CBS) without one.
                                    if let providerID = provider.tmdbWatchProviderID {
                                        onSelectFilter(.streamingService(
                                            tmdbWatchProviderID: providerID,
                                            name: provider.name,
                                            region: region
                                        ))
                                    } else {
                                        onSelectFilter(.tvNetwork(id: provider.id, name: provider.name))
                                    }
                                },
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
                                onSelect: { provider in
                                    onSelectFilter(.movieStudio(id: provider.id, name: provider.name))
                                },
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
        if sections.isEmpty, viewModel.isLoadingDiscover || viewModel.errorMessage == nil {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = viewModel.errorMessage, sections.values.allSatisfy(\.isEmpty) {
            errorState(message: error)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 34) {
                    if !trending.isEmpty {
                        TVCatalogCarousel(items: Array(trending.prefix(8)), viewModel: viewModel,
                                          isCovered: isCovered, onSelect: onSelect)
                    } else {
                        Text("tab.catalog")
                            .font(.largeTitle.bold())
                            .accessibilityAddTraits(.isHeader)
                            .padding(.leading, leadingInset)
                    }
                    watchlistPreview
                    televisionRow(.trending, subtitle: "catalog.mobile.trending.subtitle", showsRanks: true)
                    televisionProviders(isStudio: true)
                    televisionRow(.hiddenGems, subtitle: "catalog.mobile.hiddenGems.subtitle", showsRatings: true)
                    televisionGenres(isMovie: true)
                    televisionRow(.upcomingMovies, subtitle: "catalog.mobile.upcomingMovies.subtitle")
                    televisionProviders(isStudio: false)
                    televisionRow(.audienceFavoritesTV, subtitle: "catalog.mobile.audienceFavoritesTV.subtitle", showsRanks: true)
                    televisionGenres(isMovie: false)
                    televisionRow(.upcomingTV, subtitle: "catalog.mobile.upcomingTV.subtitle")
                    televisionRow(.popularMovies)
                    televisionRow(.popularTV)
                }
                .padding(.vertical, 30)
            }
            .scrollIndicators(.hidden)
            .drivesShellBar()
        }
    }

    @ViewBuilder
    private var watchlistPreview: some View {
        if let onOpenWatchlist {
            let items = viewModel.watchlist.prefix(10)
            VStack(alignment: .leading, spacing: 12) {
                MediaRowHeading(title: Text("catalog.mobile.watchlist"), subtitle: "catalog.mobile.watchlist.subtitle",
                                action: onOpenWatchlist)
                    .padding(.leading, leadingInset)
                    .padding(.trailing, metrics.rowInset)
                if !items.isEmpty {
                    RowScrollView(leading: leadingInset, trailing: metrics.rowInset,
                                  vertical: metrics.rowVerticalPadding) {
                        LazyHStack(spacing: metrics.itemSpacing) {
                            ForEach(items, id: \.stableKey) { media in
                                TVCatalogSavedCard(media: media, viewModel: viewModel, onSelect: onSelect)
                            }
                        }
                    }
                    .focusSectionCompat()
                }
            }
        }
    }

    @ViewBuilder
    private func televisionRow(_ section: CatalogBrowseSection, subtitle: LocalizedStringKey? = nil,
                               showsRanks: Bool = false, showsRatings: Bool = false) -> some View {
        if let items = viewModel.mobileSections[section], !items.isEmpty {
            SeerrHorizontalMediaRow(
                title: LocalizedStringKey(String(localized: section.title)),
                items: Array(items.prefix(14)), onItemSelected: onSelect, presentation: .artworkWithBadges,
                subtitle: subtitle, onOpenSection: { onSelectFilter(.browse(section)) },
                showsRanks: showsRanks, showsRatings: showsRatings
            )
        }
    }

    @ViewBuilder
    private func televisionGenres(isMovie: Bool) -> some View {
        let genres = isMovie ? viewModel.movieGenres : viewModel.tvGenres
        if !genres.isEmpty {
            CatalogGenreRow(titleKey: isMovie ? "catalog.section.movieGenres" : "catalog.section.tvGenres",
                            genres: genres, kind: isMovie ? .movie : .tv, onSelect: onSelectFilter)
        }
    }

    @ViewBuilder
    private func televisionProviders(isStudio: Bool) -> some View {
        let hidden = isStudio ? viewModel.hiddenStudioIDs : viewModel.hiddenNetworkIDs
        let providers = (isStudio ? CatalogProviders.studios : CatalogProviders.networks).filter { !hidden.contains($0.id) }
        if !providers.isEmpty {
            let backdrops = isStudio ? viewModel.studioBackdrops : viewModel.networkBackdrops
            CatalogProviderRow(
                titleKey: isStudio ? "catalog.section.studios" : "catalog.section.networks",
                providers: providers,
                onSelect: { provider in
                    if isStudio {
                        onSelectFilter(.movieStudio(id: provider.id, name: provider.name))
                    } else if let watchProviderID = provider.tmdbWatchProviderID {
                        onSelectFilter(.streamingService(tmdbWatchProviderID: watchProviderID, name: provider.name,
                                                          region: Locale.current.region?.identifier ?? "US"))
                    } else {
                        onSelectFilter(.tvNetwork(id: provider.id, name: provider.name))
                    }
                }, backdropFor: { provider in
                    dependencies.seerrImageURLs.backdrop(path: backdrops[provider.id], size: .covering(ImageWidth.wideCard))
                }, imageURLs: dependencies.seerrImageURLs
            )
        }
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
private struct TVCatalogCarousel: View {
    let items: [SeerrMedia]
    let viewModel: CatalogViewModel
    let isCovered: Bool
    let onSelect: (SeerrMedia) -> Void

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    @Environment(\.shellPageIsShown) private var isShown
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @FocusState private var focused: Control?
    @State private var currentKey: String?
    @State private var isVisible = false

    private enum Control: Hashable { case open, save, page(String) }

    private var media: SeerrMedia? {
        items.first(where: { $0.stableKey == currentKey }) ?? items.first
    }

    private var rotates: Bool {
        focused == nil && isShown && isVisible && !isCovered && !reducesMotion && scenePhase == .active
            && items.count > 1
    }

    var body: some View {
        if let media {
            let metrics = LayoutMetrics.current(sizeClass)
            VStack(alignment: .leading, spacing: 22) {
                Text("tab.catalog")
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: media.displayTitle).font(.system(size: 66, weight: .bold)).lineLimit(2)
                    let details = metadata(for: media)
                    if !details.isEmpty {
                        Text(verbatim: details).font(.headline.weight(.medium)).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 12) {
                        Button("detail.moreDetails", systemImage: "info.circle") { onSelect(media) }
                            .buttonStyle(.glass)
                            .focused($focused, equals: .open)
                        if viewModel.watchlistIsReady {
                            let saved = viewModel.watchlist.contains(media)
                            Button {
                                Task { await viewModel.toggleWatchlist(media) }
                            } label: {
                                Image(systemName: saved ? "star.fill" : "star")
                                    .foregroundStyle(saved ? Color.yellow : Color.primary)
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            .focused($focused, equals: .save)
                            .accessibilityLabel(Text(saved ? "catalog.mobile.watchlist.remove" : "catalog.mobile.watchlist.add"))
                        }
                    }
                    .tint(.primary)
                }
                .frame(maxWidth: 870, alignment: .leading)
                pager(current: media)
            }
            .padding(.leading, metrics.rowLeading(shellPaysLeading: shellPaysLeading))
            .padding(.trailing, metrics.rowInset)
            .padding(.vertical, 26)
            .frame(maxWidth: .infinity, minHeight: 450, alignment: .leading)
            .background { artwork(for: media) }
            .environment(\.colorScheme, .dark)
            .onScrollVisibilityChange(threshold: 0.5) { isVisible = $0 }
            .task(id: rotates ? media.stableKey : nil) {
                guard rotates else { return }
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled, let index = items.firstIndex(of: media) else { return }
                select(items[(index + 1) % items.count])
            }
        }
    }

    @ViewBuilder
    private func pager(current: SeerrMedia) -> some View {
        if items.count > 1 {
            HStack(spacing: 6) {
                ForEach(items, id: \.stableKey) { item in
                    Button { select(item) } label: {
                        Capsule()
                            .fill(.primary.opacity(item == current ? 1 : 0.38))
                            .frame(width: item == current ? 20 : 10, height: 7)
                            .frame(width: 40, height: 40)
                    }
                    .buttonStyle(.plain)
                    .focusStroke(Capsule(), isFocused: focused == .page(item.stableKey))
                    .focused($focused, equals: .page(item.stableKey))
                    .accessibilityLabel(Text(verbatim: item.displayTitle))
                    .accessibilityAddTraits(item == current ? .isSelected : [])
                }
            }
            .accessibilityIdentifier("catalog.hero.pages")
        }
    }

    private func artwork(for media: SeerrMedia) -> some View {
        let backdrop = dependencies.seerrImageURLs.backdrop(path: media.backdropPath, size: .w1280)
        let poster = dependencies.seerrImageURLs.poster(path: media.posterPath, size: .w780)
        return GeometryReader { proxy in
            AsyncCachedImage(url: backdrop ?? poster, fallbackURL: backdrop == nil ? nil : poster) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Color.Theme.surface
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
            .overlay {
                LinearGradient(colors: [.black.opacity(0.95), .black.opacity(0.5), .clear],
                               startPoint: .leading, endPoint: .trailing)
            }
            .overlay {
                LinearGradient(colors: [.black.opacity(0.4), .clear, Color.Theme.surface],
                               startPoint: .top, endPoint: .bottom)
            }
        }
        .accessibilityHidden(true)
    }

    private func metadata(for media: SeerrMedia) -> String {
        let available = media.mediaType == .movie ? viewModel.movieGenres : viewModel.tvGenres
        let genres = (media.genreIds ?? []).compactMap { id in available.first { $0.id == id }?.displayName }
        return ([media.displayYear].compactMap { $0 } + genres.prefix(3)).joined(separator: " · ")
    }

    private func select(_ media: SeerrMedia) {
        withAnimation(reducesMotion ? nil : .easeInOut(duration: 0.24)) { currentKey = media.stableKey }
    }
}

struct TVCatalogWatchlist: View {
    let viewModel: CatalogViewModel
    let onSelect: (SeerrMedia) -> Void

    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        Group {
            if !viewModel.watchlist.isEmpty {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: metrics.posterSize.width),
                                                  spacing: metrics.gridSpacing)], spacing: metrics.gridSpacing) {
                        ForEach(viewModel.watchlist, id: \.stableKey) { media in
                            TVCatalogSavedCard(media: media, viewModel: viewModel, onSelect: onSelect)
                        }
                    }
                    .padding(.horizontal, metrics.gridInset)
                    .padding(.vertical, 36)
                }
                .drivesShellBar()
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
}

private struct TVCatalogSavedCard: View {
    let media: SeerrMedia
    let viewModel: CatalogViewModel
    let onSelect: (SeerrMedia) -> Void

    @Environment(\.dependencies) private var dependencies
    @State private var fallbackPosterPath: String?

    var body: some View {
        let poster = dependencies.seerrImageURLs.poster(path: fallbackPosterPath, size: .covering(ImageWidth.card))
        FocusableCard(opensMenuOnHold: true, action: { onSelect(media) }, exposesButtonSemantics: true) { isFocused in
            SeerrMediaCard(media: media, isFocused: isFocused, posterURL: poster)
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
