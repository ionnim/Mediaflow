import SwiftUI

struct SeerrMediaCard: View {
    let media: SeerrMedia
    /// Passed by the caller (same pattern as `MediaCard`); drives the focus stroke.
    var isFocused: Bool = false
    /// An artwork URL resolved by the caller, used instead of the media's TMDB path.
    var posterURL: URL? = nil
    var presentation: MediaCardPresentation = .standard
    var artworkWidth: CGFloat? = nil
    var showsReleaseDetails = false
    var removeFromWatchlist: (() -> Void)? = nil

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass
    private var scale: CGFloat {
        presentation.scale(for: .poster, cardScale: dependencies.appearancePreferences.cardScale)
    }
    private var cardWidth: CGFloat { artworkWidth ?? LayoutMetrics.current(hSizeClass).posterSize.width * scale }
    private var cardHeight: CGFloat { cardWidth * 1.5 }
    private var cornerRadius: CGFloat { presentation.cornerRadius(for: .poster) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            posterImage
            if presentation == .standard || showsReleaseDetails { itemInfo }
        }
        .frame(width: cardWidth)
        #if !os(tvOS)
        .contextMenu {
            CatalogShareAction(media: media, poster: posterSources(using: dependencies.seerrImageURLs).primary)
            if let removeFromWatchlist {
                Button("catalog.mobile.watchlist.remove", systemImage: "star.slash", action: removeFromWatchlist)
            }
        }
        #endif
        #if os(tvOS)
        .accessibilityElement(children: .combine)
        #endif
        .accessibilityLabel(Text(verbatim: media.displayTitle), isEnabled: presentation != .standard)
    }

    func posterSources(using images: SeerrImageURL) -> (primary: URL?, fallback: URL?) {
        let poster = posterURL ?? images.poster(path: media.posterPath, size: .covering(ImageWidth.card))
        #if os(tvOS)
        // A series may only have a landscape image. Make it the primary cache
        // key so returning to the row can show the decoded image immediately.
        if poster == nil { return (images.backdrop(path: media.backdropPath, size: .w780), nil) }
        #endif
        return (poster, showsReleaseDetails ? images.backdrop(path: media.backdropPath, size: .w780) : nil)
    }

    private var posterImage: some View {
        let sources = posterSources(using: dependencies.seerrImageURLs)
        return AsyncCachedImage(
            url: sources.primary,
            fallbackURL: sources.fallback,
            showsLoadingArtwork: true
        ) { image in
            image
                .resizable()
                .aspectRatio(contentMode: .fill)
        } placeholder: {
            ZStack {
                Rectangle()
                    .fill(Color.Theme.surface)
                Image(systemName: iconForType)
                    .font(.system(size: 40))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: cardWidth, height: cardHeight)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        // Bounded for the same reason as MediaCard's poster: a fill-scaled image overflows its
        // frame, and the clip above is visual only, so the invisible part stays tappable and
        // covers the neighbour drawn before it (discussion #98).
        .contentShape(RoundedRectangle(cornerRadius: cornerRadius))
        .overlay(alignment: .topTrailing) {
            if presentation.showsOverlays, let status = media.mediaInfo?.displayStatus, status != .unknown {
                SeerrStatusBadge(status: status, compact: true)
                    .padding(8)
            }
        }
        .overlay(
            MediaFocusRing(
                cornerRadius: cornerRadius,
                isFocused: isFocused
            )
        )
    }

    private var itemInfo: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(media.displayTitle)
                .font(.caption)
                .lineLimit(1)

            if let date = showsReleaseDetails
                ? TechFacts.premiereText(media.releaseDate ?? media.firstAirDate) : media.displayYear {
                Text(verbatim: date)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var iconForType: String {
        switch media.mediaType {
        case .movie: "film"
        case .tv: "tv"
        case .person, .unknown: "person"
        }
    }
}
