import SwiftUI

struct ProgramInfoPopover: View {
    let program: JellyfinProgram
    let channel: JellyfinChannel
    /// Launch live playback when the user taps Watch Live.
    var onWatchLive: ((LivePlaybackContext) -> Void)?
    var channelIsFavorite: Bool = false
    var onToggleFavorite: (() -> Void)?
    /// Record state + toggles, from the guide's view model.
    var hasTimer: Bool = false
    var hasSeriesTimer: Bool = false
    var onToggleRecord: (() -> Void)?
    var onToggleSeriesRecord: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.liveTVPolicy) private var liveTVPolicy
    @Environment(\.horizontalSizeClass) private var hSizeClass
    /// Local mirror for snappy feedback; the view model is source of truth and persists.
    @State private var isFavorite: Bool = false
    @State private var isRecording: Bool = false
    @State private var isSeriesRecording: Bool = false

    var body: some View {
        layout
            .titleDetailChrome()
            .accessibilityAction(.escape) { dismiss() }
            .onAppear {
                isFavorite = channelIsFavorite
                isRecording = hasTimer
                isSeriesRecording = hasSeriesTimer
            }
            // Resync local mirrors when model timer state changes under the open popover (rollback /
            // reconcile); else the button kept its flipped state until reopened.
            .onChange(of: hasTimer) { _, newValue in
                isRecording = newValue
            }
            .onChange(of: hasSeriesTimer) { _, newValue in
                isSeriesRecording = newValue
            }
            .onChange(of: channelIsFavorite) { _, newValue in
                isFavorite = newValue
            }
    }

    private var layout: some View {
        let images = dependencies.jellyfinImageService
        let serverID = program.serverID ?? channel.serverID
        let posterID = program.isLibraryProgram ? program.libraryItemID : program.id
        let poster = posterID.flatMap {
            images.imageURL(itemID: $0, serverID: serverID, tag: program.primaryImageTag, maxWidth: ImageWidth.tallHero)
        }
        let backdrop = program.libraryItemID.flatMap {
            images.imageURL(itemID: $0, serverID: serverID, imageType: .backdrop, maxWidth: ImageWidth.fullBleed)
        }
        let channelArtwork = channel.primaryImageTag.flatMap {
            images.imageURL(itemID: channel.id, serverID: serverID, tag: $0, maxWidth: ImageWidth.card)
        }

        return TitleDetailPage(
            backdrop: backdrop ?? poster ?? channelArtwork,
            portraitBackdrop: poster ?? channelArtwork,
            poster: poster ?? channelArtwork,
            fitsWidePortraitArtwork: true,
            genres: program.genres ?? [],
            certification: nil,
            synopsis: nil
        ) {
            VStack(alignment: .leading, spacing: 6) {
                Text(program.name).font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                if let episodeLabel {
                    Text(episodeLabel).font(.headline).foregroundStyle(.secondary)
                }
            }
        } actions: {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                if hSizeClass == .compact {
                    VStack(alignment: .leading, spacing: 8) { actionButtons(at: context.date) }
                } else {
                    DetailActionRow { actionButtons(at: context.date) }
                }
            }
        } metadata: {
            VStack(alignment: .leading, spacing: 4) {
                Text(channel.name).font(.headline)
                if let schedule {
                    Text(verbatim: schedule).font(.subheadline).foregroundStyle(.secondary)
                }
            }
        } sections: {
            if let overview = program.overview, !overview.isEmpty {
                Text(overview).font(.body)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, LayoutMetrics.current(hSizeClass).rowInset)
            }
        }
    }

    private var schedule: String? {
        guard let start = program.startDate else { return nil }
        let startText = start.formatted(date: .abbreviated, time: .shortened)
        guard let end = program.endDate else { return startText }
        let endText = end.formatted(date: Calendar.current.isDate(start, inSameDayAs: end) ? .omitted : .abbreviated,
                                    time: .shortened)
        return "\(startText) – \(endText)"
    }

    /// Episode title > series name > S/E numbers alone, and a movie's year where none apply.
    var episodeLabel: String? { program.identityLabel }

    @ViewBuilder
    private func actionButtons(at now: Date) -> some View {
        if program.isAiring(at: now), let onWatchLive {
            GlassActionButton(title: "livetv.watchLive", systemImage: "play.fill", isProminent: true,
                              alwaysShowsLabel: true, artworkGlass: .play) {
                dismiss()
                onWatchLive(LivePlaybackContext(channel: channel, program: program))
            }
        }
        if canToggleFavorite, let onToggleFavorite {
            GlassActionButton(
                title: isFavorite ? "livetv.unfavorite" : "livetv.favorite",
                systemImage: isFavorite ? "star.fill" : "star",
                alwaysShowsLabel: true, artworkGlass: .labeled, symbolColor: isFavorite ? .yellow : nil
            ) {
                isFavorite.toggle()
                onToggleFavorite()
            }
        }
        // Record affordances only for future / currently airing programs, and only for a profile the
        // server lets manage recordings (it refuses the rest, after the button already flipped).
        if let end = program.endDate, end > now, !program.isSynthesized, !channel.isLibraryChannel,
           let onToggleRecord,
           (liveTVPolicy?.canManageLiveTv ?? (appState.activeUser?.canManageLiveTv == true)) {
            GlassActionButton(
                title: isRecording ? "livetv.cancelRecording" : "livetv.record",
                systemImage: isRecording ? "stop.circle" : "record.circle",
                alwaysShowsLabel: true, artworkGlass: .labeled,
                symbolColor: isRecording ? Color.Theme.recording : nil
            ) {
                isRecording.toggle()
                onToggleRecord()
            }
            if program.isSeries == true, let onToggleSeriesRecord {
                GlassActionButton(
                    title: isSeriesRecording ? "livetv.cancelSeriesRecording" : "livetv.recordSeries",
                    systemImage: isSeriesRecording ? "stop.circle.fill" : "record.circle.fill",
                    alwaysShowsLabel: true, artworkGlass: .labeled,
                    symbolColor: isSeriesRecording ? Color.Theme.recording : nil
                ) {
                    isSeriesRecording.toggle()
                    onToggleSeriesRecord()
                }
            }
        }
    }

    private var canToggleFavorite: Bool {
        #if os(tvOS)
        true
        #else
        !channel.isLibraryChannel
        #endif
    }
}
