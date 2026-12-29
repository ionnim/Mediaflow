import SwiftUI

/// The Mac's `PlayerLauncher`: same name, same parameters, same invisible-overlay call shape as the
/// UIKit one every detail screen already holds, so no caller has to know which platform it is on.
///
/// It presents from SwiftUI rather than from a view controller because none of the reasons the
/// other platforms present a modal `UIViewController` survive on a Mac: there is no Menu button to
/// intercept, no focus engine to keep out of, and no scene modal chain to settle. The player gets a
/// window of its own (see `MacPlayerWindowSession`), the way a Mac media app plays video: it can
/// be resized, moved to another display or made full screen without taking the library with it.
struct PlayerLauncher: View {
    @Binding var isPresented: Bool
    var measurement: PlayMeasurement?
    let item: JellyfinItem?
    let startFromBeginning: Bool
    var sharedStartSeconds: Int? = nil
    let playbackService: JellyfinPlaybackServiceProtocol
    var itemService: JellyfinItemServiceProtocol?
    let userID: String
    let preferences: PlaybackPreferences
    var trackMemory: TrackSelectionMemory?
    var spoilerPolicy: SpoilerPolicy = .disabled
    var cachedPlaybackInfo: PrefetchedPlaybackInfo?
    var preferredMediaSourceID: String?
    /// upstream #250: the tracks picked on the detail page; nil leaves them to the automatic path.
    var launchTrackPick: LaunchTrackPick?
    var playQueue: [JellyfinItem] = []
    var libraryPlayback: LibraryChannelPlaybackContext?
    var localDownload: DownloadedItem?
    var downloadStore: DownloadStore?
    var onFinishedMovie: ((JellyfinItem) -> Void)?
    var directResume: (() -> Bool)?

    @Environment(\.appearanceTheme) private var appearanceTheme
    @Environment(\.appState) private var appState
    @Environment(\.serverSession) private var serverSession
    @Environment(\.episodeRating) private var episodeRating
    @Environment(\.dependencies) private var dependencies

    /// Built once per launch and held for the life of the session. A rebuilt view model re-requests
    /// PlaybackInfo, which is the churn `PlayerLauncherHostVC` latches against on the other
    /// platforms; here the state is the latch.
    @State private var session: PlayerViewModel?

    private var serverName: String { serverSession?.server?.name ?? appState.activeServer?.name ?? "" }

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .modifier(MacPlayerSessionPresenter(
                isPresented: $isPresented, session: $session, theme: appearanceTheme,
                launchKey: item?.id,
                makeViewModel: {
                    guard directResume?() != false else { return nil }
                    return item.map(makeViewModel(for:))
                }))
    }

    private func makeViewModel(for item: JellyfinItem) -> PlayerViewModel {
        let state = appState
        let viewModel = PlayerViewModel(
            item: item,
            startFromBeginning: startFromBeginning,
            playbackService: playbackService,
            userID: userID,
            preferences: preferences,
            itemService: itemService,
            trackMemory: trackMemory,
            spoilerPolicy: spoilerPolicy,
            canTranscodeVideo: state.canTranscodeVideo(on: serverSession),
            cachedPlaybackInfo: cachedPlaybackInfo,
            preferredMediaSourceID: preferredMediaSourceID,
            launchTrackPick: launchTrackPick,
            playQueue: playQueue,
            libraryPlayback: libraryPlayback,
            serverName: serverName,
            // Handed over as a reader, not a value: a server that dies forty minutes in is exactly
            // the case the player needs it for.
            serverReachability: { state.serverReachability },
            localDownload: localDownload,
            downloadStore: downloadStore
        )
        viewModel.resumeOverrideSeconds = sharedStartSeconds.map(Double.init)
        if let serverID = serverSession?.server?.id ?? state.activeServer?.id, localDownload == nil, libraryPlayback == nil {
            let profile = ProfileKey(serverID: serverID, userID: userID)
            viewModel.streamingProgress = (dependencies.streamingProgress, profile)
            viewModel.playbackUserRoute = PlaybackUserRoute(profile, dependencies: dependencies)
        }
        viewModel.measurements.play = measurement?.take()
        viewModel.onFinishedMovie = onFinishedMovie
        if let episodeRating,
           let serverID = localDownload?.manifest.originServerID ?? serverSession?.server?.id ?? state.activeServer?.id,
           episodeRating.source == ProfileKey(serverID: serverID, userID: localDownload?.manifest.originUserID ?? userID) {
            viewModel.onFinishedEpisodeAtExit = episodeRating.finish
        }
        if onFinishedMovie != nil || (item.type == .episode && viewModel.onFinishedEpisodeAtExit != nil) {
            viewModel.onPlaybackReachedEnd = { [weak viewModel] in
                Task { @MainActor in
                    guard let viewModel else { return }
                    MacPlayerWindowSession.shared.end(viewModel)
                }
            }
        }
        return viewModel
    }
}

extension PlayerViewModel: @MainActor Identifiable {
    nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}
