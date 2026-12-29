#if !os(tvOS)
import SwiftUI

/// A reduced detail page built from the snapshot, for a download opened with no server (upstream #81).
struct OfflineDetailView: View {
    let item: DownloadedItem
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @State private var showPlayer = false
    @State private var playMeasurement: PlayMeasurement?

    private var displayName: String {
        dependencies.spoilerPolicy(userID: appState.activeUser?.id).displayName(of: item.snapshot.item)
    }

    var body: some View {
        let snapshot = item.snapshot.item
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                LocalArtwork(url: item.artworkURL(.backdrop) ?? item.artworkURL(.thumb))
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                if let seriesName = snapshot.seriesName {
                    Text(seriesName).font(.headline).foregroundStyle(.secondary)
                }
                Text(displayName).font(.title2).fontWeight(.bold)
                if let ticks = snapshot.runTimeTicks {
                    Text(Duration.seconds(Double(ticks) / 10_000_000)
                        .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                GlassActionButton(title: "detail.play", systemImage: "play.fill", isProminent: true) {
                    playMeasurement = PlayMeasurement()
                    showPlayer = true
                }
                .disabled(dependencies.downloadStore.completedItem(item.id) == nil)
                if let overview = snapshot.overview {
                    Text(overview).font(.body)
                }
            }
            .padding()
        }
        #if os(iOS)
        .modifier(MobileInlineTitle(title: Text(verbatim: displayName)))
        .toolbarVisibility(.visible, for: .navigationBar)
        .restoresEdgeSwipeBack(withHiddenToolbar: false)
        #else
        .navigationTitle(displayName)
        #endif
        .overlay {
            OfflineDownloadPlayer(download: item, isPresented: $showPlayer, measurement: playMeasurement)
                .onDisappear { playMeasurement?.cancel() }
        }
        .modifier(SeriesRatingAfterPlayback(session: dependencies.sessionRegistry.session(forServerID: item.manifest.originServerID),
                                            isPlaying: showPlayer))
    }
}

/// A local launch must retain the selected copy and its reporting session through presentation.
struct OfflineDownloadPlayer: View {
    let download: DownloadedItem
    @Binding var isPresented: Bool
    var measurement: PlayMeasurement?
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState

    var body: some View {
        let store = dependencies.downloadStore
        let home = download.manifest.originServerID.flatMap { dependencies.sessionRegistry.secondary(serverID: $0) }
        if let userID = home?.userID ?? appState.activeUser?.id ?? appState.profileKey?.userID,
           let current = store.completedItem(download.id), current.directory == download.directory,
           current.manifest.downloadID == download.manifest.downloadID {
            PlayerLauncher(
                isPresented: $isPresented,
                measurement: measurement,
                item: isPresented ? current.snapshot.item : nil,
                startFromBeginning: false,
                playbackService: home?.playbackService ?? dependencies.jellyfinPlaybackService,
                itemService: home?.itemService ?? dependencies.jellyfinItemService,
                userID: userID,
                preferences: dependencies.playbackPreferences,
                trackMemory: dependencies.trackSelectionMemory,
                localDownload: current,
                downloadStore: store
            )
            .environment(\.serverSession, home)
            .allowsHitTesting(false)
            .onChange(of: appState.requestPlayerDismissal) { _, _ in isPresented = false }
        }
    }
}
#endif
