import SwiftUI

struct MobileCatalogGenreGrid: View {
    let genres: [SeerrGenreSlide]
    let isMovie: Bool
    let posterPaths: (CatalogFilter) async -> [String]
    let onSelect: (CatalogFilter) -> Void
    var onOpenSection: (() -> Void)? = nil
    var preservesInputOrder = false

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading

    private var metrics: LayoutMetrics { LayoutMetrics.current(sizeClass) }

    private var tileSpacing: CGFloat {
        #if os(tvOS)
        22
        #else
        10
        #endif
    }

    private var leadingInset: CGFloat {
        #if os(tvOS)
        metrics.rowLeading(shellPaysLeading: shellPaysLeading)
        #else
        metrics.rowInset
        #endif
    }

    private var columns: [GridItem] {
        let count = typeSize.isAccessibilitySize ? 1 : sizeClass == .compact ? 2 : 4
        return Array(repeating: GridItem(.flexible(minimum: 0), spacing: tileSpacing), count: count)
    }

    private var orderedGenres: [SeerrGenreSlide] {
        guard !preservesInputOrder else { return genres }
        let featured = [28, 10759, 35, 18, 27, 878, 10765, 53, 10749, 16, 99, 14]
        return featured.compactMap { id in genres.first { $0.id == id } }
            + genres.filter { !featured.contains($0.id) }
    }

    static func title(isMovie: Bool) -> LocalizedStringKey {
        isMovie ? "catalog.mobile.movieGenres" : "catalog.mobile.tvGenres"
    }

    var body: some View {
        let visibleGenres = onOpenSection == nil ? orderedGenres : Array(orderedGenres.prefix(MobileBrowse.genrePreviewLimit))
        VStack(alignment: .leading, spacing: 12) {
            if let onOpenSection {
                MediaRowHeading(
                    title: Text(Self.title(isMovie: isMovie)),
                    subtitle: isMovie ? "catalog.mobile.movieGenres.subtitle" : "catalog.mobile.tvGenres.subtitle",
                    action: onOpenSection
                )
            }
            LazyVGrid(columns: columns, spacing: tileSpacing) {
                ForEach(visibleGenres) { genre in
                    let filter: CatalogFilter = isMovie ? .movieGenre(id: genre.id, name: genre.displayName)
                        : .tvGenre(id: genre.id, name: genre.displayName)
                    MobileCatalogGenreTile(title: genre.displayName, color: Self.color(for: genre.id),
                                           fallbackArtwork: (genre.backdrops ?? []).prefix(2).compactMap {
                                               dependencies.seerrImageURLs.backdrop(path: $0, size: .w780)
                                           }, loadPosters: {
                                               await posterPaths(filter).compactMap {
                                                   dependencies.seerrImageURLs.poster(path: $0, size: .w342)
                                               }
                                           }, onSelect: { onSelect(filter) })
                }
            }
            .focusSectionCompat()
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, metrics.rowInset)
    }
    private static func color(for id: Int) -> Color {
        switch id {
        case 28, 10759: Color(red: 0.48, green: 0.20, blue: 0.25)
        case 35: Color(red: 0.46, green: 0.33, blue: 0.16)
        case 18: Color(red: 0.43, green: 0.25, blue: 0.39)
        case 27: Color(red: 0.32, green: 0.23, blue: 0.52)
        case 878, 10765: Color(red: 0.23, green: 0.37, blue: 0.60)
        case 53: Color(red: 0.13, green: 0.37, blue: 0.41)
        case 10749: Color(red: 0.52, green: 0.23, blue: 0.35)
        case 16: Color(red: 0.52, green: 0.29, blue: 0.17)
        case 99: Color(red: 0.32, green: 0.38, blue: 0.18)
        case 14: Color(red: 0.17, green: 0.36, blue: 0.29)
        default: Color(hue: Double(id % 27) / 27, saturation: 0.5, brightness: 0.38)
        }
    }
}

private struct MobileCatalogGenreTile: View {
    let title: String
    let color: Color
    let fallbackArtwork: [URL]
    let loadPosters: () async -> [URL]
    let onSelect: () -> Void

    @Environment(\.appState) private var appState
    @State private var posters: [URL]?
    @State private var isInViewport = false

    var body: some View {
        let loaded = posters ?? []
        let count = posters.map { min(2, max($0.count, fallbackArtwork.count)) } ?? 2
        let slots = (0..<count).map { index in
            MobileGenreTile.Poster(url: loaded.indices.contains(index) ? loaded[index] : nil,
                                   fallbackURL: fallbackArtwork.indices.contains(index) ? fallbackArtwork[index] : nil)
        }
        MobileGenreTile(title: title, color: color, posters: slots, onSelect: onSelect)
            .onScrollVisibilityChange(threshold: 0.1) { isInViewport = $0 }
            .task(id: isInViewport ? appState.requestContentReload : nil) {
                guard isInViewport, posters == nil else { return }
                let paths = await loadPosters()
                guard !Task.isCancelled else { return }
                posters = paths
            }
    }
}

struct MobileGenreTile: View {
    struct Poster {
        let url: URL?
        var fallbackURL: URL? = nil
        var cacheKey: FilterCache.SearchGenrePosterKey? = nil
    }

    let title: String
    let color: Color
    let posters: [Poster]
    let onSelect: () -> Void

    var body: some View {
        #if os(tvOS)
        FocusableCard(action: onSelect, exposesButtonSemantics: true) { isFocused in
            artwork.overlay(MediaFocusRing(cornerRadius: 15, isFocused: isFocused))
        }
        .accessibilityLabel(Text(verbatim: title))
        #else
        Button(action: onSelect) { artwork }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: title))
        #endif
    }

    private var artwork: some View {
        let shape = RoundedRectangle(cornerRadius: 15)
        return GeometryReader { geometry in
            let width = min(geometry.size.width * 0.27, geometry.size.height * 0.49)
            LinearGradient(colors: [color, color.opacity(0.8), .black.opacity(0.7)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .background(color, in: shape)
                .overlay(alignment: .topTrailing) {
                    collage(width: width)
                        .padding(.trailing, 13)
                        .padding(.top, 9)
                        .accessibilityHidden(true)
                }
                .overlay(alignment: .bottomLeading) {
                    Text(verbatim: title)
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.8), radius: 3, y: 1)
                        .padding(10)
                }
        }
        .aspectRatio(1.75, contentMode: .fit)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(0.14)))
        .contentShape(shape)
    }

    private func collage(width: CGFloat) -> some View {
        HStack(spacing: -width * 0.30) {
            ForEach(Array(posters.enumerated()), id: \.offset) { index, poster in
                AsyncCachedImage(url: poster.url, fallbackURL: poster.fallbackURL, searchGenrePoster: poster.cacheKey) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    color.opacity(0.9)
                }
                .frame(width: width, height: width * 1.5)
                .clipShape(.rect(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.white.opacity(0.18)))
                .rotationEffect(.degrees(index == 0 ? -10 : 11))
            }
        }
    }
}
