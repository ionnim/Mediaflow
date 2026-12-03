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

    // Paginate a few items before the end so new cards land before focus reaches them.
    private let prefetchThreshold = 5

    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }
    private var leadingInset: CGFloat { metrics.rowLeading(shellPaysLeading: shellPaysLeading) }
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

            RowScrollView(leading: leadingInset, trailing: metrics.rowInset,
                          vertical: presentation == .standard ? metrics.rowVerticalPadding : 2) {
                LazyHStack(spacing: metrics.itemSpacing) {
                    // stableKey not id: TMDB ids collide across movie/tv (trending mixes both); duplicate ForEach ids cause ghost cards and focus jumps.
                    ForEach(Array(previewItems.enumerated()), id: \.element.stableKey) { index, media in
                        FocusableCard {
                            onItemSelected?(media)
                        } content: { isFocused in
                            SeerrMediaCard(media: media, isFocused: isFocused, presentation: presentation)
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
