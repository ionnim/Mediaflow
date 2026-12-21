import SwiftUI

/// The detail page's 16:9 row of trailers and extras (upstream #179, trailers since #195). Trailers
/// lead, local ones on every platform and YouTube ones where the page can embed them, then the
/// extras. The heading names what is actually in it.
///
/// Its own row rather than `HorizontalMediaRow` because a YouTube trailer is not a server item: it
/// has no id the server knows, no user data, and its still comes from YouTube.
struct TrailersAndExtrasRow: View {
    let localTrailers: [JellyfinItem]
    let youTubeTrailers: [YouTubeTrailer]
    let extras: [JellyfinItem]
    /// Overrides the heading; the season's own row names its season (upstream #243).
    var title: LocalizedStringKey?
    var youTubeArtworkFallback: URL?
    let imageURLProvider: (JellyfinItem) -> URL?
    let fallbackURLProvider: (JellyfinItem) -> URL?
    let onItemSelected: (JellyfinItem) -> Void
    let onYouTubeSelected: (YouTubeTrailer) -> Void

    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    @Environment(\.openURL) private var openURL
    #if os(tvOS)
    @Environment(\.dependencies) private var dependencies
    #endif
    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }
    private var leadingInset: CGFloat {
        shellPaysLeading ? metrics.rowLeading(shellPaysLeading: true) : metrics.rowInset
    }

    static func title(hasTrailers: Bool, hasExtras: Bool) -> LocalizedStringKey {
        switch (hasTrailers, hasExtras) {
        case (true, true): "detail.trailersAndExtras"
        case (true, false): "detail.trailers"
        default: "detail.extras"
        }
    }

    private var hasTrailers: Bool { !localTrailers.isEmpty || !youTubeTrailers.isEmpty }
    private var heading: LocalizedStringKey { title ?? Self.title(hasTrailers: hasTrailers, hasExtras: !extras.isEmpty) }
    private var subtitle: LocalizedStringKey {
        if hasTrailers && !extras.isEmpty { return "detail.title.trailersAndExtras.subtitle" }
        return hasTrailers ? "detail.title.trailers.subtitle" : "detail.title.extras.subtitle"
    }

    var body: some View {
        #if os(iOS) || os(tvOS)
        mobileRow
        #else
        VStack(alignment: .leading, spacing: 10) {
            MediaRowHeading(title: Text(heading), subtitle: subtitle)
                .padding(.leading, leadingInset)
                .padding(.trailing, metrics.rowInset)

            RowScrollView(leading: leadingInset, trailing: metrics.rowInset,
                          vertical: metrics.rowVerticalPadding) {
                LazyHStack(spacing: metrics.itemSpacing) {
                    ForEach(localTrailers, id: \.originKey) { itemCard($0) }
                    ForEach(youTubeTrailers) { trailer in
                        FocusableCard(opensMenuOnHold: true) {
                            onYouTubeSelected(trailer)
                        } content: { isFocused in
                            YouTubeTrailerCard(trailer: trailer, fallbackArtwork: youTubeArtworkFallback, isFocused: isFocused)
                        }
                        #if !os(tvOS)
                        .contextMenu {
                            Button("detail.trailer.openInYouTube", systemImage: "arrow.up.forward.app") {
                                openURL(trailer.watchURL)
                            }
                        }
                        #endif
                    }
                    ForEach(extras, id: \.originKey) { itemCard($0) }
                }
            }
            .focusSectionCompat()
        }
        #endif
    }

    #if os(iOS) || os(tvOS)
    private enum Clip: Identifiable {
        case local(JellyfinItem), remote(YouTubeTrailer)

        var id: String {
            switch self {
            case .local(let item): "local-\(item.originKey)"
            case .remote(let trailer): "remote-\(trailer.id)"
            }
        }

        var hasLibraryMenu: Bool {
            if case .local = self { return true }
            return false
        }
    }

    private var mobileRow: some View {
        let all = localTrailers.map(Clip.local) + youTubeTrailers.map(Clip.remote) + extras.map(Clip.local)
        #if os(tvOS)
        let width = metrics.landscapeSize.width * dependencies.appearancePreferences.cardScale
        let vertical = metrics.rowVerticalPadding
        #else
        let width = metrics.landscapeSize.width * (hSizeClass == .compact ? 1.36 : 1.18)
        let vertical: CGFloat = 2
        #endif
        return VStack(alignment: .leading, spacing: 9) {
            Group {
                if all.count > MobileBrowse.widePreviewLimit {
                    NavigationLink {
                        MobileBrowsePage(title: Text(heading)) {
                            #if os(tvOS)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: width), spacing: metrics.itemSpacing)],
                                      spacing: metrics.itemSpacing) {
                                ForEach(all) { clip in mobileCard(clip, width: width) }
                            }
                            .padding(.horizontal, metrics.rowInset)
                            .padding(.vertical, vertical)
                            #else
                            LazyVStack(spacing: 14) {
                                ForEach(all) { clip in mobileCard(clip, width: width) }
                            }
                            .frame(maxWidth: .infinity)
                            #endif
                        }
                        .detailCoverPush(hidesTabBar: false)
                    } label: {
                        MediaRowHeading(title: Text(heading), subtitle: subtitle, showsChevron: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    #if os(tvOS)
                    .buttonStyle(SectionHeadingButtonStyle())
                    #else
                    .buttonStyle(.plain)
                    #endif
                } else {
                    MediaRowHeading(title: Text(heading), subtitle: subtitle)
                }
            }
            .padding(.horizontal, metrics.rowInset)

            RowScrollView(leading: leadingInset, trailing: metrics.rowInset, vertical: vertical) {
                LazyHStack(spacing: metrics.itemSpacing) {
                    ForEach(all.prefix(MobileBrowse.widePreviewLimit)) { clip in mobileCard(clip, width: width) }
                }
            }
            .focusSectionCompat()
        }
    }

    private func mobileCard(_ clip: Clip, width: CGFloat) -> some View {
        let label: String
        let image: URL?
        let fallback: URL?
        let placeholderArtwork: URL?
        let action: () -> Void
        switch clip {
        case .local(let item):
            label = item.name
            image = imageURLProvider(item)
            fallback = fallbackURLProvider(item)
            placeholderArtwork = nil
            action = { onItemSelected(item) }
        case .remote(let trailer):
            label = trailer.title ?? String(localized: "detail.trailer")
            image = trailer.thumbnailURL
            fallback = trailer.fallbackThumbnailURL
            placeholderArtwork = youTubeArtworkFallback
            action = { onYouTubeSelected(trailer) }
        }
        let artwork = Color.Theme.surface
            .frame(width: width, height: width * 9 / 16)
            .overlay {
                TrailerCardArtwork(url: image, fallbackURL: fallback, placeholderArtwork: placeholderArtwork) {
                    Image(systemName: "play.rectangle").font(.title2).foregroundStyle(.secondary)
                }
            }
            .overlay(alignment: .bottomLeading) {
                Text(verbatim: label).font(.subheadline.weight(.semibold)).lineLimit(2)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.bottom, 11).padding(.top, 25)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.linearGradient(colors: [.clear, .black.opacity(0.9)],
                                                startPoint: .top, endPoint: .bottom))
            }
            .clipShape(.rect(cornerRadius: 13))
            .contentShape(.rect(cornerRadius: 13))
        #if os(tvOS)
        let card = FocusableCard(opensMenuOnHold: clip.hasLibraryMenu,
                                 action: action, exposesButtonSemantics: true) { isFocused in
            artwork.overlay(MediaFocusRing(cornerRadius: 13, isFocused: isFocused))
        }
        .accessibilityLabel(Text(verbatim: label))
        return Group {
            switch clip {
            case .local(let item):
                card.mediaContextMenu(for: item) { onItemSelected($0) }
            case .remote:
                card
            }
        }
        #else
        return Button(action: action) { artwork }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: label))
            .contextMenu {
                if case .remote(let trailer) = clip {
                    Button("detail.trailer.openInYouTube", systemImage: "arrow.up.forward.app") { openURL(trailer.watchURL) }
                }
            }
        #endif
    }
    #endif

    private func itemCard(_ item: JellyfinItem) -> some View {
        FocusableCard(opensMenuOnHold: true) {
            onItemSelected(item)
        } content: { isFocused in
            MediaCard(
                item: item,
                imageURL: imageURLProvider(item),
                fallbackURL: fallbackURLProvider(item),
                style: .landscape,
                isFocused: isFocused
            )
        }
        .mediaContextMenu(for: item) { onItemSelected($0) }
    }
}

/// A landscape `MediaCard` for a trailer that lives on YouTube: same size, corner, focus ring and
/// caption, with YouTube's own still and "YouTube" where a server item shows its year.
private struct YouTubeTrailerCard: View {
    let trailer: YouTubeTrailer
    let fallbackArtwork: URL?
    let isFocused: Bool

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass

    private var cardSize: CGSize {
        let base = LayoutMetrics.current(hSizeClass).size(for: .landscape)
        let scale = dependencies.appearancePreferences.cardScale
        return CGSize(width: base.width * scale, height: base.height * scale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TrailerCardArtwork(url: trailer.thumbnailURL, fallbackURL: trailer.fallbackThumbnailURL,
                               placeholderArtwork: fallbackArtwork) {
                ZStack {
                    Rectangle()
                        .fill(Color.Theme.surface)
                    Image(systemName: "play.rectangle")
                        .font(.system(size: 40))
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(width: cardSize.width, height: cardSize.height)
            .clipShape(RoundedRectangle(cornerRadius: ArtworkCorner.radius))
            .contentShape(RoundedRectangle(cornerRadius: ArtworkCorner.radius))
            .overlay(
                MediaFocusRing(
                    cornerRadius: ArtworkCorner.radius,
                    isFocused: isFocused
                )
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(trailer.title ?? String(localized: "detail.trailer"))
                    .font(.caption)
                    .lineLimit(1)
                Text(verbatim: "YouTube")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(width: cardSize.width)
        .accessibilityElement(children: .combine)
    }
}

private struct TrailerCardArtwork<Placeholder: View>: View {
    let url: URL?
    let fallbackURL: URL?
    /// Keep title artwork visible while YouTube loads and if neither of its thumbnails is available.
    let placeholderArtwork: URL?
    @ViewBuilder let placeholder: () -> Placeholder

    var body: some View {
        AsyncCachedImage(url: url, fallbackURL: fallbackURL) { image in
            image.resizable().scaledToFill()
        } placeholder: {
            if let placeholderArtwork {
                AsyncCachedImage(url: placeholderArtwork) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    placeholder()
                }
            } else {
                placeholder()
            }
        }
    }
}
