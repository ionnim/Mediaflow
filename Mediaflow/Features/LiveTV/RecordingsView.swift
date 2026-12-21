import SwiftUI

/// Recordings + scheduled timers (the "Aufnahmen" segment). Recordings are plain JellyfinItems and
/// launch the normal VOD player.
struct RecordingsView<Header: View>: View {
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.serverSession) private var serverSessionOverride
    @Environment(\.liveTVPolicy) private var liveTVPolicy
    let model: RecordingsViewModel
    @ViewBuilder let sectionHeader: () -> Header

    @State private var playerItem: JellyfinItem?
    @State private var isPlayerPresented = false
    @State private var recordingToDelete: JellyfinItem?

    private var imageService: JellyfinImageService { dependencies.jellyfinImageService }
    /// The server the Live TV tab runs against (upstream #85).
    private var session: ServerSession { serverSessionOverride ?? dependencies.sessionRegistry.active }
    private var sessionUserID: String? { session.isActive ? dependencies.activeUserID : session.userID }
    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }

    /// Same rule as the detail pages: the server's own CanDelete (it knows a DVR-only deletion grant),
    /// else the account policy.
    private func canDelete(_ item: JellyfinItem) -> Bool {
        item.canDelete ?? policy.canDeleteContent
    }

    private var canManageLiveTv: Bool { policy.canManageLiveTv }

    private var policy: LiveTVPolicy {
        liveTVPolicy ?? LiveTVPolicy(isActiveSource: true, activeUser: appState.activeUser, sessionUser: nil)
    }

    /// tvOS/iPad keep the fixed 4-column grid; compact goes adaptive so landscape tiles fit ~2-up
    /// on a phone (the poster-scaled gridMinimum would pack three cramped columns).
    private var recordingColumns: [GridItem] {
        if hSizeClass == .compact {
            [GridItem(.adaptive(minimum: 160), spacing: metrics.gridSpacing, alignment: .leading)]
        } else {
            Array(repeating: GridItem(.flexible(), spacing: 32), count: 4)
        }
    }

    var body: some View {
        ScrollView {
            sectionHeader()
            LazyVStack(alignment: .leading, spacing: hSizeClass == .compact ? 28 : 36) {
                recordingsSection
                scheduledSection
                seriesSection
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, metrics.rowInset)
            .padding(.vertical, 16)
        }
        .scrollIndicators(.hidden)
        .themedRootBackground()
        .drivesShellBar()
        .task { await model.load() }
        .overlay {
            if let userID = sessionUserID {
                PlayerLauncher(
                    isPresented: $isPlayerPresented,
                    item: playerItem,
                    startFromBeginning: false,
                    playbackService: session.playbackService,
                    itemService: session.itemService,
                    userID: userID,
                    preferences: dependencies.playbackPreferences,
                    trackMemory: dependencies.trackSelectionMemory,
                    spoilerPolicy: dependencies.spoilerPolicy(userID: userID),
                    cachedPlaybackInfo: nil
                )
                .allowsHitTesting(false)
            }
        }
        .alert(
            Text("livetv.recordings.deleteConfirm"),
            isPresented: Binding(
                get: { recordingToDelete != nil },
                set: { if !$0 { recordingToDelete = nil } }
            )
        ) {
            Button("livetv.recordings.delete", role: .destructive) {
                if let item = recordingToDelete {
                    Task { await model.deleteRecording(item) }
                }
                recordingToDelete = nil
            }
            Button("common.cancel", role: .cancel) { recordingToDelete = nil }
        }
        .alert(
            Text("livetv.recording.error.title"),
            isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { if !$0 { model.errorMessage = nil } }
            )
        ) {
            Button("common.ok", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    // MARK: - Recordings

    private var recordingsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            MediaRowHeading(title: Text("livetv.recordings.title"))
            if model.recordings.isEmpty {
                if model.isLoading {
                    #if os(iOS) || os(tvOS)
                    MobileLoadingGrid(style: .landscape, columns: recordingColumns)
                    #else
                    ProgressView().frame(maxWidth: .infinity, minHeight: 140)
                    #endif
                } else {
                    emptyRow("livetv.recordings.empty", symbol: "record.circle")
                }
            } else {
                LazyVGrid(columns: recordingColumns, alignment: .leading, spacing: metrics.gridSpacing) {
                    ForEach(model.recordings) { item in
                        RecordingCard(
                            item: item,
                            imageURL: imageService.backdropURL(for: item, maxWidth: ImageWidth.wideCard),
                            fallbackURL: imageService.imageURL(itemID: item.id, serverID: item.serverID,
                                tag: item.imageTags?.primary, maxWidth: ImageWidth.wideCard),
                            isInProgress: model.isInProgress(item),
                            onPlay: {
                                playerItem = item
                                isPlayerPresented = true
                            },
                            onDelete: canDelete(item) ? { recordingToDelete = item } : nil
                        )
                    }
                }
                .focusSectionCompat()
            }
        }
    }

    // MARK: - Scheduled

    private var scheduledSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            MediaRowHeading(title: Text("livetv.recordings.scheduled"))
            if model.timers.isEmpty && !model.isLoading {
                emptyRow("livetv.recordings.scheduledEmpty", symbol: "calendar")
            } else {
                ForEach(model.timers) { timer in
                    TimerRow(
                        title: timer.name ?? "",
                        subtitle: timerSubtitle(timer),
                        isSeries: timer.seriesTimerId != nil,
                        onCancel: canManageLiveTv ? { Task { await model.cancelTimer(timer) } } : nil
                    )
                }
            }
        }
        .focusSectionCompat()
    }

    @ViewBuilder
    private var seriesSection: some View {
        if !model.seriesTimers.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                MediaRowHeading(title: Text("livetv.recordings.seriesTimers"))
                ForEach(model.seriesTimers) { timer in
                    TimerRow(
                        title: timer.name ?? "",
                        subtitle: timer.channelName,
                        isSeries: true,
                        onCancel: canManageLiveTv ? { Task { await model.cancelSeriesTimer(timer) } } : nil
                    )
                }
            }
            .focusSectionCompat()
        }
    }

    private func emptyRow(_ title: LocalizedStringKey, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.Theme.restFillFaint, in: .rect(cornerRadius: ArtworkCorner.radius))
    }

    private func timerSubtitle(_ timer: LiveTvTimer) -> String? {
        var parts: [String] = []
        if let channel = timer.channelName { parts.append(channel) }
        if let start = timer.startDate {
            parts.append(start.formatted(date: .abbreviated, time: .shortened))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// 16:9 recording card: backdrop, title, runtime line, in-progress badge. Select plays; delete goes
/// through a dedicated focusable trash chip.
private struct RecordingCard: View {
    let item: JellyfinItem
    let imageURL: URL?
    let fallbackURL: URL?
    /// Server-confirmed via IsInProgress (see RecordingsViewModel.inProgressIDs); item.status stays empty on modern Jellyfin recordings.
    let isInProgress: Bool
    let onPlay: () -> Void
    /// nil when this profile may not delete it: no trash chip at all.
    let onDelete: (() -> Void)?

    /// "1h 32m" runtime; JellyfinItem has no display-ready date (premiereDate is a raw string), so runtime stands in.
    private var runtimeLabel: String? {
        guard let ticks = item.runTimeTicks, ticks > 0 else { return nil }
        return ticks.ticksToDurationDisplay
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            FocusableCard(action: onPlay) { focused in
                VStack(alignment: .leading, spacing: 8) {
                    LiveTVArtwork(imageURL: imageURL, fallbackURL: fallbackURL,
                                  symbol: "record.circle", isFocused: focused)
                        .overlay(alignment: .topLeading) {
                            if isInProgress {
                                Label("livetv.recordings.inProgress", systemImage: "record.circle")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(Color.Theme.recording, in: .capsule)
                                    .padding(6)
                            }
                        }
                    Text(item.name).font(.headline).lineLimit(2)
                }
            }
            HStack {
                Text(runtimeLabel ?? "").font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if let onDelete {
                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash").font(.caption)
                            #if os(tvOS)
                            .tvIconButtonFace(diameter: 54)
                            #else
                            .padding(5)
                            #endif
                    }
                    #if os(tvOS)
                    .tvIconButtonStyle()
                    #else
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .tint(.primary)
                    #endif
                    .accessibilityLabel(Text("livetv.recordings.delete"))
                }
            }
        }
    }
}

private struct TimerRow: View {
    let title: String
    let subtitle: String?
    let isSeries: Bool
    /// nil without Live TV management rights: the row stays (and stays focusable, so the list scrolls)
    /// but offers no cancel.
    let onCancel: (() -> Void)?

    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: isSeries ? "record.circle.fill" : "record.circle")
                .foregroundStyle(Color.Theme.recording)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if onCancel != nil {
                Text("livetv.recordings.cancelTimer")
                    .font(.caption.bold())
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.Theme.restFillStrong, in: .capsule)
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 20)
        .background(focused ? Color.Theme.focusFill : Color.Theme.restFillFaint, in: .rect(cornerRadius: ArtworkCorner.radius))
        .focusStroke(cornerRadius: ArtworkCorner.radius, isFocused: focused)
        .focusableSurface()
        .focused($focused)
        .stableTap(isFocused: focused) { onCancel?() }
    }
}
