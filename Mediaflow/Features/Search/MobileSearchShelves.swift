import SwiftUI

struct MobileSearchPremiere: Identifiable {
    enum Source {
        case movie(SeerrMedia)
        case episode(JellyfinItem, series: JellyfinItem)
    }

    let source: Source
    let day: String
    let date: Date

    var id: String {
        switch source {
        case .movie(let media): media.stableKey
        case .episode(let item, _): "episode-\(item.originKey)"
        }
    }

    var title: String {
        switch source {
        case .movie(let media): media.displayTitle
        case .episode(_, let series): series.name
        }
    }

    init?(_ media: SeerrMedia) {
        guard media.mediaType == .movie, let title = media.title,
              title.range(of: #"[А-Яа-яЁё]"#, options: .regularExpression) != nil,
              let day = media.releaseDate else { return nil }
        self.init(source: .movie(media), day: day)
    }

    init?(episode: JellyfinItem) {
        guard episode.type == .episode, episode.userData?.played != true,
              let id = episode.seriesId, !id.isEmpty,
              let title = episode.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
              let raw = episode.premiereDate else { return nil }
        var series = JellyfinItem(seriesStub: id, name: title)
        series.serverID = episode.serverID
        self.init(source: .episode(episode, series: series), day: raw)
    }

    private init?(source: Source, day: String) {
        // Both sources name a Gregorian day. Jellyfin often adds a UTC midnight suffix.
        guard let release = ReleaseDay(day), let interval = release.interval(in: .current) else { return nil }
        self.source = source
        self.day = release.isoDate
        self.date = interval.start
    }

    func episodeDetail(policy: SpoilerPolicy) -> String? {
        guard case .episode(let item, _) = source else { return nil }
        let line = EpisodeMetadataFormatter.episodeLine(under: title, season: item.parentIndexNumber,
            episode: item.indexNumber, title: policy.visibleTitle(of: item)?.trimmingCharacters(in: .whitespacesAndNewlines))
        return line.isEmpty ? String(localized: "spoiler.episode") : line
    }

    func artwork(using dependencies: DependencyContainer) -> (primary: URL?, fallback: URL?) {
        switch source {
        case .movie(let media):
            let images = dependencies.seerrImageURLs
            return (images.backdrop(path: media.backdropPath, size: .w780),
                    images.poster(path: media.posterPath, size: .w342))
        case .episode(let item, _):
            return (dependencies.jellyfinImageService.seriesArtworkURL(for: item, maxWidth: 768), nil)
        }
    }

    /// The same profile-scoped programme for Search, Home and WidgetKit. Fetch the
    /// server schedule once, independently of Seerr movie pagination.
    @MainActor static func upcoming(_ scope: Feed.Scope = .preview, using dependencies: DependencyContainer,
                                    profile: ProfileKey, headless: Bool = false, whileCurrent: () -> Bool) async -> Feed {
        let feed = Feed()
        guard whileCurrent(), dependencies.matchesReadProfile(profile, headless: headless), !Task.isCancelled else { return feed }
        let library = dependencies.jellyfinLibraryService
        async let schedule = try? library.getUpcoming(userID: profile.userID, limit: HomeUpcoming.serverListLimit)
        await feed.load(scope, using: dependencies.seerrDiscoverService, whileCurrent: whileCurrent)
        let episodes = await schedule ?? []
        guard whileCurrent(), dependencies.matchesReadProfile(profile, headless: headless), !Task.isCancelled else { return Feed() }
        let allowed = DroppedSeriesStore.filter(episodes, serverID: profile.serverID, scope: profile.storageScope)
        feed.setEpisodes(allowed.compactMap { item in
            guard item.serverID == nil || item.serverID == profile.serverID else { return nil }
            return item.stamped(serverID: profile.serverID)
        })
        return feed
    }

    /// Keep every match on a fetched page in Seerr's popularity order. The shelf only draws
    /// the first two, but opening the section can resume at the next page without skipping any.
    @MainActor @Observable
    final class Feed {
        enum Scope { case preview, section }
        private static let previewCount = 2
        private static let limit = 30
        let fetchedAt = Date.now
        private(set) var items: [MobileSearchPremiere] = []
        private(set) var nextPage: Int? = 1
        private(set) var isLoading = false
        private(set) var loadFailed = false
        @ObservationIgnored private var requestID = UUID()

        private var episodes: [MobileSearchPremiere] = []

        func setEpisodes(_ schedule: [JellyfinItem]) {
            let today = Calendar.current.startOfDay(for: .now)
            var seen = Set<String>()
            episodes = Array(schedule.compactMap { MobileSearchPremiere(episode: $0) }
                .filter { $0.date >= today && seen.insert($0.id).inserted }
                .sorted { $0.date < $1.date }.prefix(HomeUpcoming.limit))
        }

        var visibleItems: [MobileSearchPremiere] {
            let today = Calendar.current.startOfDay(for: .now)
            let movies = items.filter { $0.date >= today }
            let series = episodes.filter { $0.date >= today }
            guard !series.isEmpty else { return movies }
            // Keep each source's order and let a two-card preview show both kinds.
            var result: [MobileSearchPremiere] = []
            for index in 0..<max(movies.count, series.count) {
                if index < movies.count { result.append(movies[index]) }
                if index < series.count { result.append(series[index]) }
            }
            return result
        }

        var preview: [MobileSearchPremiere] { Array(visibleItems.prefix(Self.previewCount)) }

        // A sparse preview must still let the viewer reach matching titles on later pages.
        var showsShelf: Bool { !visibleItems.isEmpty || (nextPage ?? 1) > 1 }

        func load(_ scope: Scope, using service: SeerrDiscoverServiceProtocol, whileCurrent: () -> Bool) async {
            await load(scope, whileCurrent: whileCurrent) { page in
                try await service.upcomingMovies(page: page, language: "ru")
            }
        }

        func load(_ scope: Scope, whileCurrent: () -> Bool,
                  fetch: (Int) async throws -> SeerrDiscoverResult) async {
            guard nextPage != nil, !Task.isCancelled, whileCurrent() else { return }
            let request = UUID()
            requestID = request
            isLoading = true
            loadFailed = false
            defer { if requestID == request { isLoading = false } }

            let target = scope == .preview ? Self.previewCount : Self.limit
            // Language and date filtering can reject entire pages. Bound each user action.
            let pageBudget = scope == .preview ? 2 : 5
            let today = Calendar.current.startOfDay(for: .now)
            items.removeAll { $0.date < today }
            var seen = Set(items.map(\.id))
            for _ in 0..<pageBudget {
                guard items.count < target, let number = nextPage,
                      !Task.isCancelled, whileCurrent(), requestID == request else { return }
                guard let page = try? await fetch(number) else {
                    if requestID == request { loadFailed = true }
                    return
                }
                guard !Task.isCancelled, whileCurrent(), requestID == request else { return }
                var additions: [MobileSearchPremiere] = []
                for media in page.results {
                    guard let premiere = MobileSearchPremiere(media), premiere.date >= today,
                          seen.insert(premiere.id).inserted else { continue }
                    additions.append(premiere)
                    if items.count + additions.count == Self.limit { break }
                }
                items.append(contentsOf: additions)
                nextPage = number < page.totalPages && !page.results.isEmpty && items.count < Self.limit
                    ? number + 1 : nil
            }
        }
    }
}

#if os(iOS) || os(tvOS)
struct MobileSearchPremieresShelf: View {
    let premieres: [MobileSearchPremiere]
    var columnCount = 1
    let onOpenSection: () -> Void
    let onSelect: (MobileSearchPremiere) -> Void

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        VStack(alignment: .leading, spacing: 12) {
            MediaRowHeading(title: Text("search.mobile.soon"), subtitle: "search.mobile.soon.subtitle", action: onOpenSection)
            if !premieres.isEmpty {
                MobileSearchPremieresGrid(premieres: premieres, columnCount: columnCount, rowSpacing: 12, onSelect: onSelect)
            }
        }
        .padding(.leading, metrics.rowLeading(shellPaysLeading: shellPaysLeading))
        .padding(.trailing, metrics.rowInset)
    }
}

private struct MobileSearchPremieresGrid: View {
    let premieres: [MobileSearchPremiere]
    let columnCount: Int
    let rowSpacing: CGFloat
    let onSelect: (MobileSearchPremiere) -> Void

    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        #if os(tvOS)
        // The entire card lifts on focus, including its date and caption.
        let spacing = LayoutMetrics.current(sizeClass).gridSpacing
        let verticalSpacing = max(rowSpacing, spacing)
        #else
        let spacing: CGFloat = 16
        let verticalSpacing = rowSpacing
        #endif
        let columns = Array(repeating: GridItem(.flexible(), spacing: spacing, alignment: .top), count: columnCount)
        LazyVGrid(columns: columns, spacing: verticalSpacing) {
            ForEach(premieres) { premiere in
                MobileSearchPremiereCard(premiere: premiere, onSelect: onSelect)
            }
        }
        .focusSectionCompat()
    }
}

private struct MobileSearchPremiereCard: View {
    let premiere: MobileSearchPremiere
    let onSelect: (MobileSearchPremiere) -> Void

    @Environment(\.dependencies) private var dependencies
    @Environment(\.locale) private var locale
    #if os(tvOS)
    @Environment(\.appearanceTheme) private var appearanceTheme
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .title) private var dateWidth = 72
    @FocusState private var isFocused: Bool
    #else
    @ScaledMetric(relativeTo: .title) private var dateWidth = 44
    #endif

    var body: some View {
        let date = premiere.date
        let format = Date.FormatStyle.dateTime.day().month(.wide).locale(locale)
        let dateLine = date.formatted(Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
                                     ? format : format.year())
        #if os(tvOS)
        Button { onSelect(premiere) } label: {
            layout(dateLine: dateLine) {
                artwork()
                    .focusStroke(cornerRadius: 15, isFocused: isFocused)
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
        }
        .buttonStyle(GridCardButtonStyle())
        .focused($isFocused)
        .accessibilityLabel(Text(verbatim: premiere.title))
        .accessibilityValue(caption(dateLine))
        .accessibilityIdentifier("search.premiere.\(premiere.id)")
        #else
        layout(dateLine: dateLine) {
            Button { onSelect(premiere) } label: {
                artwork()
            }
            .buttonStyle(.plain)
        }
        #endif
    }

    private func layout<Artwork: View>(dateLine: String, @ViewBuilder artwork: () -> Artwork) -> some View {
        let date = premiere.date
        return HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 0) {
                Text(date, format: .dateTime.month(.abbreviated).locale(locale))
                    .font(.caption2.weight(.semibold)).textCase(.uppercase)
                    #if os(tvOS)
                    .foregroundStyle((colorScheme == .dark ? appearanceTheme.palette.control : appearanceTheme.palette.navigation).color)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    #else
                    .foregroundStyle(.tint)
                    #endif
                Text(date, format: .dateTime.day().locale(locale)).font(.title.bold().monospacedDigit())
            }
            .frame(width: dateWidth)
            .padding(.top, 4)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 7) {
                artwork()
                caption(dateLine).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }

    private func caption(_ dateLine: String) -> Text {
        let policy = dependencies.spoilerPolicy(userID: dependencies.activeProfileKey?.userID)
        if let detail = premiere.episodeDetail(policy: policy) {
            return Text(verbatim: "\(dateLine) · \(detail)")
        }
        return Text("search.mobile.soon.inTheaters \(dateLine)")
    }

    private func artwork() -> some View {
        let urls = premiere.artwork(using: dependencies)
        return Color.Theme.surfaceElevated.aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay {
                AsyncCachedImage(url: urls.primary, fallbackURL: urls.fallback) { image in
                    image.resizable().scaledToFill()
                } placeholder: { Color.Theme.surfaceElevated }
            }
            .overlay(alignment: .bottomLeading) {
                Text(verbatim: premiere.title).font(.headline.bold()).foregroundStyle(.white).lineLimit(2)
                    .shadow(color: .black.opacity(0.82), radius: 2, y: 1)
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            }
            .clipShape(.rect(cornerRadius: 15))
            .contentShape(Rectangle())
    }
}

struct MobileSearchPremieresPage: View {
    let currentFeed: () -> MobileSearchPremiere.Feed?
    var emptyMessage: LocalizedStringKey? = "home.mobile.premieres.empty"
    var columnCount = 1
    @Environment(\.dependencies) private var dependencies
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selection: MobileSearchPremiere?
    @State private var attempt = 0

    private struct LoadID: Equatable {
        let feed: ObjectIdentifier?
        let attempt: Int
    }

    var body: some View {
        let feed = currentFeed()
        let premieres = feed?.visibleItems ?? []
        let id = LoadID(feed: feed.map(ObjectIdentifier.init), attempt: attempt)
        MobileBrowsePage(title: Text("search.mobile.soon")) {
            if premieres.isEmpty, feed?.nextPage == nil, let emptyMessage {
                ContentUnavailableView(emptyMessage, systemImage: "calendar")
            } else if !premieres.isEmpty {
                MobileSearchPremieresGrid(premieres: premieres, columnCount: columnCount, rowSpacing: 18) {
                    selection = $0
                }
                .padding(.horizontal, LayoutMetrics.current(sizeClass).rowInset)
                .frame(maxWidth: columnCount == 1 ? 680 : .infinity)
                .frame(maxWidth: .infinity)
            }
            if let feed, feed.nextPage != nil {
                if feed.isLoading {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Button("catalog.browse.loadMore") { attempt += 1 }.frame(maxWidth: .infinity)
                }
            }
        }
        .task(id: scenePhase == .active ? id : nil) {
            guard scenePhase == .active, let feed else { return }
            await feed.load(.section, using: dependencies.seerrDiscoverService) { currentFeed() === feed }
        }
        .detailCover(item: $selection) { premiere in
            switch premiere.source {
            case .episode(_, let series): DetailRouterView(item: series)
            case .movie(let media):
                #if os(tvOS)
                CatalogDetailView(media: media, opensLibraryDetail: true)
                #else
                CatalogDetailView(media: media)
                #endif
            }
        }
    }
}

struct MobileSearchGenreShelf: View {
    let genres: [JellyfinGenre]
    let profile: ProfileKey
    let onOpenSection: () -> Void
    let onSelect: (JellyfinGenre) -> Void

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        VStack(alignment: .leading, spacing: 12) {
            MediaRowHeading(title: Text("search.mobile.genres"), subtitle: "search.mobile.genres.subtitle", action: onOpenSection)
                .padding(.leading, metrics.rowLeading(shellPaysLeading: shellPaysLeading))
                .padding(.trailing, metrics.rowInset)
            MobileSearchGenreGrid(genres: Array(genres.prefix(MobileBrowse.genrePreviewLimit)), profile: profile, onSelect: onSelect)
        }
    }
}

private struct MobileSearchGenreGrid: View {
    let genres: [JellyfinGenre]
    let profile: ProfileKey
    let onSelect: (JellyfinGenre) -> Void

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        let count = typeSize.isAccessibilitySize ? 1 : sizeClass == .compact ? 2 : 4
        #if os(tvOS)
        let spacing = metrics.itemSpacing
        #else
        let spacing: CGFloat = 10
        #endif
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: spacing), count: count), spacing: spacing) {
            ForEach(Array(genres.enumerated()), id: \.element.id) { index, genre in
                MobileSearchGenreTile(genre: genre, profile: profile,
                                      color: Color(hue: Double(index % 11) / 11, saturation: 0.45, brightness: 0.41),
                                      onSelect: { onSelect(genre) })
                    .id(genre)
            }
        }
        .id(profile)
        .padding(.leading, metrics.rowLeading(shellPaysLeading: shellPaysLeading))
        .padding(.trailing, metrics.rowInset)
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
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.shellPageIsShown) private var pageIsShown
    @State private var artwork: FilterCache.SearchGenreArtwork?
    @State private var loadLane: AsyncSemaphore.Lane?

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
        let width = ImageWidth.card
        let posters = artwork?.posters.prefix(2).enumerated().map { index, entry in
            let url = images.imageURL(itemID: entry.itemID, serverID: profile.serverID, imageType: entry.imageType,
                                      tag: entry.tag, maxWidth: width)
            let fallback = entry.fallbackBackdropTag.flatMap {
                images.imageURL(itemID: entry.itemID, serverID: profile.serverID, imageType: .backdrop,
                                tag: $0, maxWidth: width)
            }
            let key = FilterCache.SearchGenrePosterKey(identity: identity, genreID: genre.id, slot: index,
                                                        artwork: entry, width: width)
            return MobileGenreTile.Poster(url: url, fallbackURL: fallback, cacheKey: key)
        }
        MobileGenreTile(title: genre.name, color: color,
                        posters: posters ?? [.init(url: nil), .init(url: nil)], onSelect: onSelect)
            .onGeometryChange(for: AsyncSemaphore.Lane?.self) { proxy in
                SearchGenreArtworkLoader.lane(size: proxy.size, viewport: proxy.bounds(of: .scrollView))
            } action: { loadLane = $0 }
            // Keep the task ID stable when a prepared tile becomes visible. Its request and both
            // image views continue in place, without a second path that fetches the same artwork.
            .task(id: pageIsShown && scenePhase == .active && loadLane != nil ? appState.requestContentReload : nil) {
                guard pageIsShown, scenePhase == .active, let loadLane, artwork?.isFresh() != true else { return }
                let client = dependencies.jellyfinClient
                let token = client.accessToken
                let entry = try? await AsyncSemaphore.Lane.$requestContext.withValue(loadLane) {
                    try await SearchGenreArtworkLoader.resolve(for: genre, identity: identity, whileCurrent: {
                        appState.profileKey == profile && client.accessToken == token
                    }) { query in
                        try await dependencies.jellyfinLibraryService.getItems(userID: profile.userID, query: query).items
                    }
                }
                guard let entry, !Task.isCancelled, appState.profileKey == profile, client.accessToken == token else { return }
                artwork = entry
            }
    }
}

enum SearchGenreArtworkLoader {
    // The scroll view's bounds are expressed in the tile's local coordinates. Only the next
    // row gets a head start, using Jellyfin's two background slots while it is offscreen.
    nonisolated static func lane(size: CGSize, viewport: CGRect?) -> AsyncSemaphore.Lane? {
        guard let viewport, !viewport.isEmpty, size.width > 0, size.height > 0 else { return nil }
        let tile = CGRect(origin: .zero, size: size)
        if viewport.intersects(tile) { return .interactive }
        return viewport.intersects(tile.offsetBy(dx: 0, dy: -size.height)) ? .background : nil
    }

    static func resolve(for genre: JellyfinGenre, identity: CacheIdentity, cache: FilterCache = .shared,
                        whileCurrent: () -> Bool, fetch: (ItemQuery) async throws -> [JellyfinItem]) async throws
        -> FilterCache.SearchGenreArtwork {
        func checkSession() throws {
            guard !Task.isCancelled, whileCurrent() else { throw CancellationError() }
        }
        try checkSession()
        if let cached = cache.searchGenreArtwork(for: genre, identity: identity), cached.isFresh() { return cached }
        let selection = MobileSearchLibrarySection.genre(genre).query(limit: 24)
        let ranked = LibrarySort(key: .rating, descending: true).applied(to: selection)

        func candidates(imageType: ImageType) async throws -> [JellyfinItem] {
            try checkSession()
            var query = ranked
            query.fields = GenreTilePick.fields("Tags")
            query.enableTotalRecordCount = false
            query.enableUserData = false
            query.imageTypes = [imageType]
            let items = try await fetch(query)
            try checkSession()
            return items
        }

        let primary = try await candidates(imageType: .primary)
        var posters = GenreTilePick.searchArtwork(for: genre, primaryItems: primary)
        if posters.count < 2 {
            do {
                let backdrops = try await candidates(imageType: .backdrop)
                posters = GenreTilePick.searchArtwork(for: genre, primaryItems: primary, backdropItems: backdrops)
            } catch where !posters.isEmpty && !(error is CancellationError) {
                // A failed fallback can still leave one good primary image.
            }
        }
        try checkSession()
        return cache.setSearchGenreArtwork(posters, for: genre, identity: identity)
    }
}

struct MobileSearchGenresPage: View {
    let genres: [JellyfinGenre]
    let profile: ProfileKey
    @State private var selection: JellyfinGenre?

    var body: some View {
        MobileBrowsePage(title: Text("search.mobile.genres")) {
            if genres.isEmpty {
                ContentUnavailableView("home.mobile.genres.empty", systemImage: "tag")
            } else {
                MobileSearchGenreGrid(genres: genres, profile: profile, onSelect: { selection = $0 })
            }
        }
        .detailCover(item: $selection) {
            MobileSearchLibrarySection.genre($0).destination(profile: profile, usesLibraryFilters: true)
        }
    }
}
#endif
