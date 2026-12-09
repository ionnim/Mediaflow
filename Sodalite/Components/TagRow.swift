import SwiftUI

struct TagRow: View {
    let title: LocalizedStringKey
    /// A heading the user typed, shown as is instead of `title`.
    var verbatimTitle: String? = nil
    var subtitle: LocalizedStringKey? = nil
    let tags: [TagCardData]
    var onTagSelected: ((TagCardData) -> Void)?

    @Environment(\.horizontalSizeClass) private var hSizeClass
    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MediaRowHeading(title: verbatimTitle.map { Text(verbatim: $0) } ?? Text(title), subtitle: subtitle)
                .padding(.horizontal, metrics.rowInset)

            RowScrollView(leading: metrics.rowInset, trailing: metrics.rowInset,
                          vertical: metrics.rowVerticalPadding) {
                LazyHStack(spacing: metrics.itemSpacing) {
                    ForEach(tags) { tag in
                        GenreCard(data: tag) {
                            onTagSelected?(tag)
                        }
                    }
                }
            }
            .focusSectionCompat()
        }
    }
}

struct TagCardData: Identifiable, Sendable {
    let genre: JellyfinGenre
    let backdropURL: URL?

    var id: String { genre.id }
    var name: String { genre.name }
}

struct GenreCard: View {
    let data: TagCardData
    let action: () -> Void

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass

    var body: some View {
        ArtworkTile(
            title: data.name,
            artworkURL: data.backdropURL,
            size: LayoutMetrics.current(hSizeClass)
                .tileSize(cardScale: dependencies.appearancePreferences.cardScale),
            action: action
        ) {
            ArtworkTileSurface()
        }
    }
}
