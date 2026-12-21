#if !os(tvOS)
import SwiftUI

/// One downloaded show, season by season (upstream #81).
struct DownloadedSeriesView: View {
    let seriesID: String
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var playback: DownloadedItem?
    // The launcher consumes playback as soon as the mobile session starts.
    @State private var playbackServerID: String?

    private var inset: CGFloat { LayoutMetrics.current(sizeClass).rowInset }

    var body: some View {
        let series = DownloadsGrouping.group(Array(dependencies.downloadStore.items.values)).series.first { $0.id == seriesID }
        let title = series.map { Text(verbatim: $0.name) } ?? Text("downloads.section.series")
        page(title: title, episodesBySeason: series?.seasons ?? [])
            .overlay {
                if let playback {
                    OfflineDownloadPlayer(download: playback, isPresented: Binding(
                        get: { self.playback != nil },
                        set: { if !$0 { self.playback = nil } }
                    ))
                }
            }
            .modifier(SeriesRatingAfterPlayback(session: dependencies.sessionRegistry.session(forServerID: playbackServerID),
                                                isPlaying: playback != nil))
    }

    private func page(title: Text, episodesBySeason: [DownloadsGrouping.Season]) -> some View {
        #if os(iOS)
        MobileBrowsePage(title: title) { seasons(episodesBySeason) }
        #else
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                title.font(.largeTitle.bold()).padding(.horizontal, inset)
                seasons(episodesBySeason)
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
                    ForEach(season.episodes) { episode in
                        DownloadShelfRow(ids: [episode.id]) {
                            Button {
                                let copy = dependencies.downloadStore.completedItem(episode.id)
                                playbackServerID = copy?.manifest.originServerID
                                playback = copy
                            } label: {
                                DownloadRow(item: episode)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("downloads.episode.\(episode.id)")
                        }
                    }
                }
            }
        }
        .padding(.horizontal, inset)
    }
}
#endif
