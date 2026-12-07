#if !os(tvOS)
import SwiftUI

/// One downloaded show, season by season (Sodalite#81).
struct DownloadedSeriesView: View {
    let seriesID: String
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var inset: CGFloat { LayoutMetrics.current(sizeClass).rowInset }

    var body: some View {
        let series = DownloadsGrouping.group(Array(dependencies.downloadStore.items.values)).series.first { $0.id == seriesID }
        let title = series.map { Text(verbatim: $0.name) } ?? Text("downloads.section.series")
        #if os(iOS)
        MobileBrowsePage(title: title) { seasons(series?.seasons ?? []) }
        #else
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                title.font(.largeTitle.bold()).padding(.horizontal, inset)
                seasons(series?.seasons ?? [])
            }
            .padding(.vertical, 16)
        }
        .themedRootBackground()
        #endif
    }

    private func seasons(_ seasons: [DownloadsGrouping.Season]) -> some View {
        LazyVStack(alignment: .leading, spacing: 24) {
            ForEach(seasons) { season in
                let heading = Text(verbatim: season.name.isEmpty ? "S\(season.number ?? 0)" : season.name)
                DownloadShelf(title: heading) {
                    ForEach(season.episodes) { DownloadedTitleLink(item: $0) }
                }
            }
        }
        .padding(.horizontal, inset)
    }
}
#endif
