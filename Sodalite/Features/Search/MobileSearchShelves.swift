#if os(iOS) || os(tvOS)
import SwiftUI

struct MobileSearchPremiere: Identifiable {
    let media: SeerrMedia
    let date: Date
    var id: String { media.stableKey }

    init?(_ media: SeerrMedia) {
        guard media.mediaType == .movie, let title = media.title,
              title.range(of: #"[А-Яа-яЁё]"#, options: .regularExpression) != nil,
              let raw = media.releaseDate, raw.count == 10,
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

    static func upcoming(using service: SeerrDiscoverServiceProtocol, whileCurrent: () -> Bool) async -> [Self] {
        var upcoming: [Self] = []
        var seen = Set<String>()
        let startToday = Calendar.current.startOfDay(for: .now)
        let limit = 30
        var pageNumber = 1
        while upcoming.count < limit, !Task.isCancelled, whileCurrent() {
            guard let page = try? await service.upcomingMovies(page: pageNumber, language: "ru") else { break }
            for media in page.results {
                guard let premiere = Self(media), premiere.date >= startToday,
                      seen.insert(premiere.id).inserted else { continue }
                upcoming.append(premiere)
            }
            guard pageNumber < page.totalPages, !page.results.isEmpty else { break }
            pageNumber += 1
        }
        // Seerr returns the upcoming movies in descending popularity order.
        return Array(upcoming.prefix(limit))
    }
}

struct MobileSearchPremieresShelf: View {
    let premieres: [MobileSearchPremiere]
    var columnCount = 1
    let onOpenSection: () -> Void
    let onSelect: (SeerrMedia) -> Void

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        VStack(alignment: .leading, spacing: 12) {
            MediaRowHeading(title: Text("search.mobile.soon"), subtitle: "search.mobile.soon.subtitle", action: onOpenSection)
            MobileSearchPremieresGrid(premieres: Array(premieres.prefix(2)), columnCount: columnCount,
                                      rowSpacing: 12, onSelect: onSelect)
        }
        .padding(.leading, metrics.rowLeading(shellPaysLeading: shellPaysLeading))
        .padding(.trailing, metrics.rowInset)
    }
}

private struct MobileSearchPremieresGrid: View {
    let premieres: [MobileSearchPremiere]
    let columnCount: Int
    let rowSpacing: CGFloat
    let onSelect: (SeerrMedia) -> Void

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
    let onSelect: (SeerrMedia) -> Void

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
        let media = premiere.media
        let format = Date.FormatStyle.dateTime.day().month(.wide).locale(locale)
        let dateLine = date.formatted(Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
                                     ? format : format.year())
        #if os(tvOS)
        Button { onSelect(media) } label: {
            layout(dateLine: dateLine) {
                artwork(for: media)
                    .focusStroke(cornerRadius: 15, isFocused: isFocused)
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
        }
        .buttonStyle(GridCardButtonStyle())
        .focused($isFocused)
        .accessibilityLabel(Text(verbatim: media.displayTitle))
        .accessibilityValue(Text("search.mobile.soon.inTheaters \(dateLine)"))
        .accessibilityIdentifier("search.premiere.\(premiere.id)")
        #else
        layout(dateLine: dateLine) {
            Button { onSelect(media) } label: {
                artwork(for: media)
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
                Text("search.mobile.soon.inTheaters \(dateLine)").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func artwork(for media: SeerrMedia) -> some View {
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
}

struct MobileSearchPremieresPage: View {
    let premieres: [MobileSearchPremiere]
    var emptyMessage: LocalizedStringKey? = "home.mobile.premieres.empty"
    var columnCount = 1
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selection: SeerrMedia?

    var body: some View {
        MobileBrowsePage(title: Text("search.mobile.soon")) {
            if premieres.isEmpty, let emptyMessage {
                ContentUnavailableView(emptyMessage, systemImage: "calendar")
            } else {
                MobileSearchPremieresGrid(premieres: premieres, columnCount: columnCount, rowSpacing: 18) {
                    selection = $0
                }
                .padding(.horizontal, LayoutMetrics.current(sizeClass).rowInset)
                .frame(maxWidth: columnCount == 1 ? 680 : .infinity)
                .frame(maxWidth: .infinity)
            }
        }
        .detailCover(item: $selection) {
            #if os(tvOS)
            CatalogDetailView(media: $0, opensLibraryDetail: true)
            #else
            CatalogDetailView(media: $0)
            #endif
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
        .detailCover(item: $selection) { MobileSearchLibrarySection.genre($0).destination(profile: profile) }
    }
}
#endif
