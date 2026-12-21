import SwiftUI

struct SeerrHorizontalMediaRow: View {
    let title: LocalizedStringKey
    let items: [SeerrMedia]
    var isLoadingMore: Bool = false
    var onItemSelected: ((SeerrMedia) -> Void)?
    var onNeedsMore: (() -> Void)?
    var presentation: MediaCardPresentation = .standard
    var subtitle: LocalizedStringKey? = nil
    var onOpenSection: (() -> Void)? = nil
    var showsRanks = false
    var showsRatings = false
    var showsReleaseDetails = false
    var leadingCollection: SeerrCollectionLink? = nil
    #if os(tvOS)
    @FocusState private var shelfHasFocus: Bool
    @FocusState private var collectionHasFocus: Bool
    @State private var enteredCollectionID: Int?
    #endif

    // Paginate a few items before the end so new cards land before focus reaches them.
    private let prefetchThreshold = 5

    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }
    private var leadingInset: CGFloat { metrics.rowLeading(shellPaysLeading: shellPaysLeading) }
    private var verticalInset: CGFloat {
        #if os(tvOS)
        return presentation == .standard ? metrics.rowVerticalPadding : 14
        #else
        return presentation == .standard ? metrics.rowVerticalPadding : 2
        #endif
    }
    #if os(iOS) || os(tvOS)
    private var previewLimit: Int {
        MobileBrowse.posterPreviewLimit - (leadingCollection == nil ? 0 : 1)
    }
    #endif

    private var previewItems: ArraySlice<SeerrMedia> {
        #if os(iOS) || os(tvOS)
        items.prefix(previewLimit)
        #else
        items[...]
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: presentation == .standard ? 12 : 9) {
            heading
                .padding(.leading, leadingInset)
                .padding(.trailing, metrics.rowInset)

            RowScrollView(leading: leadingInset, trailing: metrics.rowInset, vertical: verticalInset) {
                LazyHStack(spacing: metrics.itemSpacing) {
                    if let leadingCollection {
                        SeerrCollectionPoster(collection: leadingCollection.collection, open: leadingCollection.open)
                            #if os(tvOS)
                            .focused($collectionHasFocus)
                            #endif
                    }
                    // stableKey not id: TMDB ids collide across movie/tv (trending mixes both); duplicate ForEach ids cause ghost cards and focus jumps.
                    ForEach(Array(previewItems.enumerated()), id: \.element.stableKey) { index, media in
                        FocusableCard {
                            onItemSelected?(media)
                        } content: { isFocused in
                            SeerrMediaCard(media: media, isFocused: isFocused, presentation: presentation,
                                           showsReleaseDetails: showsReleaseDetails)
                                .overlay(alignment: .bottomLeading) {
                                    if showsRanks {
                                        shelfBadge((index + 1).formatted(), symbol: nil)
                                    } else if showsRatings, let score = media.voteAverage, score > 0 {
                                        shelfBadge(score.formatted(.number.precision(.fractionLength(1))), symbol: "star.fill")
                                    }
                                }
                        }
                        .onAppear {
                            if index >= items.count - prefetchThreshold {
                                onNeedsMore?()
                            }
                        }
                    }

                    if isLoadingMore {
                        ProgressView()
                            .frame(width: metrics.posterSize.width, height: metrics.posterSize.height)
                    }
                }
            }
            .focusSectionCompat()
            #if os(tvOS)
            .focused($shelfHasFocus)
            .onChange(of: shelfHasFocus) { _, entered in
                // A short row can receive focus on its far end from the hero.
                // Only aim the first entry. Back must restore the chosen movie.
                guard entered, let id = leadingCollection?.collection.id, enteredCollectionID != id else { return }
                enteredCollectionID = id
                if !collectionHasFocus { collectionHasFocus = true }
            }
            #endif
        }
    }

    private func shelfBadge(_ label: String, symbol: String?) -> some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).foregroundStyle(.yellow) }
            Text(verbatim: label).foregroundStyle(.white)
        }
        .font(.headline.weight(.bold).monospacedDigit())
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.black.opacity(0.7), in: .capsule)
        .padding(9)
    }

    @ViewBuilder
    private var heading: some View {
        #if os(iOS) || os(tvOS)
        if onOpenSection == nil, items.count > previewLimit {
            NavigationLink {
                MobileSeerrShelfPage(title: Text(title), items: items, leadingCollection: leadingCollection)
                    .detailCoverPush(hidesTabBar: false)
            } label: {
                MediaRowHeading(title: Text(title), subtitle: subtitle, showsChevron: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            #if os(tvOS)
            .buttonStyle(SectionHeadingButtonStyle())
            #else
            .buttonStyle(.plain)
            #endif
        } else {
            MediaRowHeading(title: Text(title), subtitle: subtitle, action: onOpenSection)
        }
        #else
        MediaRowHeading(title: Text(title), subtitle: subtitle, action: onOpenSection)
        #endif
    }
}

/// TMDB movie and collection IDs overlap. The collection has its own action
/// and lives outside the media ForEach, including in the full shelf.
struct SeerrCollectionLink {
    let collection: SeerrCollectionRef
    let open: () -> Void
    let destination: () -> CatalogCollectionView
}

struct SeerrCollectionPoster: View {
    let collection: SeerrCollectionRef
    var artworkWidth: CGFloat? = nil
    let open: () -> Void
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let presentation = MediaCardPresentation.artworkOnly
        let scale = presentation.scale(for: .poster, cardScale: dependencies.appearancePreferences.cardScale)
        let width = artworkWidth ?? LayoutMetrics.current(sizeClass).posterSize.width * scale
        let radius = presentation.cornerRadius(for: .poster)
        let images = dependencies.seerrImageURLs
        FocusableCard(action: open, exposesButtonSemantics: true) { isFocused in
            AsyncCachedImage(url: images.poster(path: collection.posterPath, size: .covering(ImageWidth.card)),
                             fallbackURL: images.backdrop(path: collection.backdropPath, size: .w780),
                             showsLoadingArtwork: true) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                ArtworkTileSurface().overlay(ArtworkTileLabel(title: collection.name))
            }
            .frame(width: width, height: width * 1.5)
            .clipShape(.rect(cornerRadius: radius))
            .contentShape(.rect(cornerRadius: radius))
            .overlay(MediaFocusRing(cornerRadius: radius, isFocused: isFocused))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(verbatim: collection.name))
            .accessibilityHint(Text("catalog.collection.view"))
            .accessibilityIdentifier("catalog.collection.poster.\(collection.id)")
        }
    }
}
