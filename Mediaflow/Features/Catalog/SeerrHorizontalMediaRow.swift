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
    private var previewItems: ArraySlice<SeerrMedia> {
        #if os(iOS)
        items.prefix(MobileBrowse.posterPreviewLimit)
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
        #if os(iOS)
        if onOpenSection == nil, items.count > MobileBrowse.posterPreviewLimit {
            NavigationLink {
                MobileSeerrShelfPage(title: Text(title), items: items)
                    .detailCoverPush(hidesTabBar: false)
            } label: {
                MediaRowHeading(title: Text(title), subtitle: subtitle, showsChevron: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            MediaRowHeading(title: Text(title), subtitle: subtitle, action: onOpenSection)
        }
        #else
        MediaRowHeading(title: Text(title), subtitle: subtitle, action: onOpenSection)
        #endif
    }
}
