import SwiftUI

// Observe the ID in a small modifier. Reading it in the parent re-evaluates
// the whole season section on every press, even when both episodes are visible.
private struct EpisodeFocusObserver: ViewModifier {
    let selection: FocusState<String?>.Binding
    let changed: (String?, String?) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: selection.wrappedValue, changed)
    }
}

private extension View {
    func onEpisodeFocusChange(_ selection: FocusState<String?>.Binding,
                              perform: @escaping (String?, String?) -> Void) -> some View {
        #if os(tvOS)
        modifier(EpisodeFocusObserver(selection: selection, changed: perform))
        #else
        onChange(of: selection.wrappedValue, perform)
        #endif
    }
}

struct SeriesDetailView: View {
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.serverSession) private var serverSessionOverride
    /// The item's own server in a combined Home, the active one otherwise (upstream #85).
    private var session: ServerSession { .forDetail(serverSessionOverride, dependencies) }
    private var sessionUserID: String? { session.detailUserID(appState: appState) }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    @State private var popAfterSheetDismiss = false
    @State private var viewModel: DetailViewModel?
    @State private var selectedEpisode: JellyfinItem?
    @State private var navigateToItem: JellyfinItem?
    @State private var navigateToPerson: PersonRoute?
    @State private var castDirectory: PersonDirectory?
    @State private var navigateToSeerrRequest: SeerrMedia?
    @State private var backdropURL: URL?
    @State private var tallBackdropURL: URL?
    @State private var showPlayer = false
    @Environment(\.pendingHomePlay) private var pendingHomePlay
    @State private var playMeasurement: PlayMeasurement?
    @State private var playItem: JellyfinItem?
    #if os(tvOS)
    @Environment(\.tvHeroTrailerHandoff) private var heroTrailer
    #endif
    #if !os(tvOS)
    /// upstream #195: the remote trailer playing in YouTube's embedded player.
    @State private var youTubeTrailer: YouTubeTrailer?
    #endif
    @State private var playFromBeginning = false
    @State private var sharedStartSeconds: Int?
    /// upstream #81: the episode or season whose download rung is being asked for.
    @State private var downloadTarget: DownloadTarget?
    /// upstream #81: one launch that streams a downloaded episode instead of playing the file.
    @State private var streamFromServer = false
    @State private var versionChoice: VersionPickerChoice?
    /// Which version the play target runs; keyed to that target, so tapping the next episode drops it (upstream #139).
    @State private var versionPick = VersionSelection()
    /// The pick under the profile's version order, read fresh so a changed setting applies at once.
    private var versionSelection: VersionSelection {
        versionPick.ordered(dependencies.playbackPreferences.versionOrder)
    }
    /// Audio and subtitles picked for the play target (upstream #250), keyed to it like the version.
    @State private var trackPick = TrackPickSelection()
    @State private var trackChoice: TrackPickerChoice?
    @State private var metadataTarget: MetadataEditorTarget?
    @State private var collectionTarget: CollectionPickerTarget?
    /// The play target's full detail on the show page, where the target comes from the slim episode
    /// list and carries no files. Read for versions and tracks only: its user data is as old as the
    /// fetch, so progress and resume still come from the list entry.
    @State private var playTargetDetail: JellyfinItem?
    /// Play launched from the glass-panel Play button vs an episode card; player-dismiss restores focus to the right control (else Down jumped past the seasons row to cast).
    @State private var playOriginatedFromPlayButton = false
    /// Outer vertical ScrollView proxy; player-dismiss scrolls back to the episode row else the nil-flicker focus restore leaves the page stuck at the top.
    @State private var episodeRowScrollProxy: ScrollViewProxy?
    @FocusState private var focusedSeasonID: String?
    @FocusState private var focusedEpisodeID: String?
    @FocusState private var focusBridgeActive: Bool
    /// Play button enters the hierarchy only after isLoading flips false, so the focus engine has nothing to auto-land on at first paint; pushed explicitly via .onChange below.
    @FocusState private var playButtonFocused: Bool
    /// Which control in the action row holds focus, nil while focus is anywhere else on the page.
    /// The secondaries leave the focus engine for that time, so an up-move out of the content can
    /// only land on Play (upstream #53, and #146 once the overview box that used to answer this went
    /// away). See `DetailAction`.
    @FocusState private var focusedAction: DetailAction?
    @State private var isPresentingDeleteSheet: Bool = false
    @State private var isPresentingMoreDetails = false
    @State private var isPresentingSeasonOverview = false
    @State private var selectedMissingNumber: Int?
    @State private var episodeDetails: JellyfinItem?
    /// upstream #146 round 3: Watched on a SERIES is the one control on the page that cannot be
    /// undone by pressing it again. The server cascades the mark to every episode and drops the
    /// show out of Resume, and pressing it a second time marks the whole show UNWATCHED rather than
    /// restoring what it replaced, so a mis-press costs per-episode progress a viewer may be three
    /// seasons into. Single episodes stay a plain toggle; they act on one asset and reverse cleanly.
    @State private var isConfirmingPlayedChange = false
    #if !os(iOS)
    /// The series' own rating or one episode's, told apart by the prompt's item id (upstream #48).
    @State private var ratingPrompt: RatingPrompt?
    #endif
    /// Seerr service for the catalog similar row, nil while the Catalog tab is hidden: switching it off is a parental measure (upstream #62), so the catalog has to be gone here as well, exactly as in Search and on person pages.
    private var catalogSimilarService: SeerrMediaServiceProtocol? {
        dependencies.appearancePreferences.isTabHidden(.catalog) ? nil : dependencies.seerrMediaService
    }

    /// See `MovieDetailView.canDelete(_:)`: the item's own `CanDelete` decides wherever the server
    /// sent it, the user policy is the fallback for a response without it (upstream #146).
    private func canDelete(_ item: JellyfinItem) -> Bool {
        guard session.allowsDelete else { return false }
        if let serverAnswer = item.canDelete { return serverAnswer }
        return appState.activeUser?.canDeleteContent == true
    }

    /// Seerr service for the TMDB / IMDb / RT scores, nil without a Seerr connection or with both rating switches off.
    private var ratingsService: SeerrMediaServiceProtocol? {
        let prefs = dependencies.appearancePreferences
        guard appState.isSeerrConnected, prefs.showCommunityRating || prefs.showCriticRating else { return nil }
        return dependencies.seerrMediaService
    }

    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }
    /// Center the transport controls on a portrait iPhone.
    private var isPhonePortrait: Bool {
        #if os(iOS)
        hSizeClass == .compact && vSizeClass != .compact
        #else
        false
        #endif
    }

    private func deletionSeasonOptions(from seasons: [JellyfinItem]) -> [MediaDeletionSheet.SeasonOption] {
        seasons.map { season in
            MediaDeletionSheet.SeasonOption(
                id: season.id,
                seasonNumber: season.indexNumber ?? 0,
                title: season.name
            )
        }
    }

    /// Whether Menu has a series state to go back to, or has to leave the page. See the type.
    @State private var episodeOrigin = EpisodeStateOrigin()
    @State private var episodeRedirectDone = false
    /// Sticky: set when the episode row had focus so the season bar's onChange distinguishes "scrolled up from episodes" from "tabbing between tabs" and snaps focus back to the playing season (else tvOS lands on whichever tab is geographically above the last episode).
    @State private var episodesHadFocus = false
    /// Last focused region in the season+episode block; the focus bridge reads it to tell which direction a cross-row jump came from without inspecting @FocusState (already nil mid-transition).
    @State private var lastFocusedArea: FocusArea = .none
    private enum FocusArea { case none, season, episode }
    /// Bridge season→episode writes the target episode id here; the episode-row ScrollViewReader scrolls it into the LazyHStack then writes focusedEpisodeID, since a focusedEpisodeID write for an unrendered card is a silent no-op (right-side-takes-two-clicks case).
    @State private var pendingEpisodeFocus: String?
    /// The player return sets this alongside pendingEpisodeFocus: the row jumps instead of animating, because the focus write lands mid-animation and the focus engine's own scroll then stops it short of the card.
    @State private var pendingEpisodeFocusIsReturn = false
    /// upstream #230: the finished episode and the one the page moved on to. The player return and the
    /// advance arrive in either order, and whichever comes second aims the row at the successor.
    @State private var episodeAdvance: (from: String, to: String)?
    /// The card the last player return aimed focus at, so an advance that lands after it knows the
    /// viewer came back through the row and not through Play.
    @State private var returnFocusEpisodeID: String?
    /// Bridge episode→season synopsis. Plain @State for the same reason as pendingEpisodeFocus: the box owns its own @FocusState and defers the write itself.
    @State private var pendingSeasonOverviewFocus = false
    #if os(tvOS)
    @FocusState private var seasonMenuFocused: Bool
    #endif
    /// Which card the episode row aims at, so a return from above lands there instead of scrolling the row back to the start. Fed by the way OUT of the row and by the player's in-session item switches; see EpisodeRowAim for why it is never fed on the way in.
    @State private var episodeAim = EpisodeRowAim()
    /// The episode the player session is on while it sits in front of the page. The row scrolls to it behind the modal, so the card the return restore aims at is already rendered when the player closes.
    @State private var episodeRowFollowID: String?
    /// Which cast card holds focus, for the row's entry aim (upstream #146 round 2). Same rule as the
    /// movie page: the first entry lands on the first card, after that the row remembers.
    @FocusState private var focusedCastID: String?
    @State private var castEntryAimed = false
    /// Horizontal offset of the episode row, so a season switch can return it to the row's real start (its inset included) instead of to the first card's leading edge.
    @State private var episodeRowPosition = ScrollPosition()
    @State private var episodeRowOverflows = false
    /// Gates the isLoading crossfade so it stays inert during the cover's present transition (the viewModel is built lazily in onAppear, so isLoading flips while the fullScreenCover dissolves in and animating those flips reads as an ugly top-left fly-in). Same fix as MovieDetailView.
    @State private var didSettleIn = false

    let item: JellyfinItem
    /// Seeds the preselected episode for an episode-route open (DetailRouterView .episode) so the panel paints from snapshot and the VM lands on the right season. nil for a normal series open.
    var initialEpisode: JellyfinItem? = nil
    /// TopShelf playAction: fire the primary play action once, as soon as a play target exists.
    var autoPlay: Bool = false
    var autoPlayFromBeginning: Bool = false
    var sharedSeconds: Int? = nil
    @State private var didAutoPlay = false
    /// Play was pressed while the target was still resolving; the target-keyed task honours it on arrival.
    @State private var pendingPlayRequest = false

    /// Re-keys the autoplay task whenever the resolved play target changes, so it also runs for
    /// whatever target already exists at first render. `autoPlay` is part of the key because the
    /// flag can arrive after the target does, and that late arrival has to re-run the check.
    private var autoPlayTargetKey: String {
        guard let vm = viewModel else { return "\(autoPlay)-no-vm" }
        return "\(autoPlay)-\(playTarget(vm: vm)?.id ?? "no-target")"
    }

    /// Gated on playTarget rather than hasFullDetail: the latter describes the series, not whether a playable episode has been resolved yet.
    private func maybeAutoPlay() {
        guard autoPlay, !didAutoPlay, let vm = viewModel,
              let target = playTarget(vm: vm) else { return }
        didAutoPlay = true
        requestPlay(target, fromBeginning: autoPlayFromBeginning, fromPlayButton: true, pending: pendingHomePlay)
    }

    /// Honour a Play press that arrived while the target was still resolving. Same key as autoplay, so it runs the moment getNextUp lands.
    private func maybePendingPlay() {
        guard pendingPlayRequest, !showPlayer, versionChoice == nil,
              let vm = viewModel, let target = playTarget(vm: vm) else { return }
        pendingPlayRequest = false
        requestPlay(target, fromBeginning: false, fromPlayButton: true)
    }

    /// `fromPlayButton` preserves the focus-restoration origin flag the trigger sites set. Play starts
    /// the version the page shows; the picker is the version button's job now (upstream #139).
    private func requestPlay(_ episode: JellyfinItem, fromBeginning: Bool, fromPlayButton: Bool,
                             pending: PlayMeasurement? = nil) {
        episodeAdvance = nil
        returnFocusEpisodeID = nil
        playItem = viewModel?.resolvedForPlayback(episode) ?? episode
        playFromBeginning = fromBeginning
        playOriginatedFromPlayButton = fromPlayButton
        playMeasurement = pending ?? PlayMeasurement()
        showPlayer = true
    }

    private var displayItem: JellyfinItem {
        selectedEpisode ?? viewModel?.item ?? item
    }

    private var isShowingEpisode: Bool {
        selectedEpisode != nil
    }

    /// Synopsis overview. Slim-sourced episodes (Home/search) lack Overview until the detail fetch backfills it (seconds late on slow CDNs), so fall back to the matching episode-list entry (carries Overview) and the synopsis paints with the episode row (upstream #15).
    private var displayOverview: String? {
        if let overview = displayItem.overview, !overview.isEmpty {
            return overview
        }
        if let id = selectedEpisode?.id,
           let match = viewModel?.episodes.first(where: { $0.id == id }),
           let overview = match.overview, !overview.isEmpty {
            return overview
        }
        return nil
    }

    var body: some View {
        ZStack {
            pageBackground.ignoresSafeArea()

            if let vm = viewModel, !vm.isLoading {
                contentOverlay(vm: vm)
            } else {
                #if os(tvOS)
                // Keep Menu available while waiting for the first detail render.
                Button("") { dismiss() }
                    .opacity(0)
                #endif
            }
        }
        .animation(didSettleIn ? .easeInOut(duration: 0.25) : nil, value: viewModel?.isLoading)
        // Menu returns to the series state rather than dismissing the page (upstream #146). The page
        // swaps its header for an episode rather than pushing a screen, so tvOS had nothing to pop
        // and Menu went straight past it to the detail cover: opening an episode cost the whole show
        // page to get back out of.
        //
        // Only when a series state is actually BEHIND this one. An episode opened from Continue
        // Watching arrives with the page already in the episode state, and intercepting there put a
        // series page the viewer never asked for between them and Home, which is one press more than
        // before (Vincent, device, 2026-09-14).
        //
        // Via the nil-passing helper, because an empty closure would swallow the press that has to
        // reach the cover or the navigation stack behind it (upstream #140).
        .onExitCommandIfEnabled(isShowingEpisode && episodeOrigin.hasSeriesStateBehind, perform: closeEpisodeState)
        .titleDetailChrome(share: .init(item: viewModel?.item ?? item, serverID: session.server?.id,
                                       hasFullDetail: viewModel?.hasFullDetail == true,
                                       displayName: viewModel?.item.name ?? item.name,
                                       poster: viewModel?.posterURL(for: viewModel?.item ?? item),
                                       episode: selectedEpisode))
        .sharedMoment(sharedSeconds, target: viewModel?.isLoading == false && selectedEpisode?.id == initialEpisode?.id
                      ? selectedEpisode : nil) { seconds in
            guard let selectedEpisode, selectedEpisode.id == initialEpisode?.id else { return }
            sharedStartSeconds = seconds
            requestPlay(selectedEpisode, fromBeginning: seconds == 0, fromPlayButton: false)
        }
        .downloadRungDialog(target: $downloadTarget)
        .modifier(DetailPlaybackUpdates(model: viewModel, session: session, playing: showPlayer, selection: $selectedEpisode))
        .onDisappear { playMeasurement?.cancel() }
        .onChange(of: showPlayer) { _, isShowing in
            if !isShowing { playMeasurement?.cancel() }
            #if os(tvOS)
            if isShowing { heroTrailer?.stop() }
            #endif
            guard !isShowing else { return }
            sharedStartSeconds = nil
            streamFromServer = false
            // The pick was for that start. What the viewer chose then lives in track memory, and a
            // Resume must not override a change made in the player since (upstream #250).
            trackPick = TrackPickSelection()
        }
        .overlay {
            if let userID = sessionUserID {
                PlayerLauncher(
                    isPresented: $showPlayer,
                    measurement: playMeasurement,
                    item: playItem,
                    startFromBeginning: playFromBeginning || (playItem.flatMap { viewModel?.wasMarkedPlayedInSession($0) } ?? false),
                    sharedStartSeconds: sharedStartSeconds,
                    playbackService: session.playbackService,
                    itemService: session.itemService,
                    userID: userID,
                    preferences: dependencies.playbackPreferences,
                    trackMemory: dependencies.trackSelectionMemory,
                    spoilerPolicy: dependencies.spoilerPolicy(userID: appState.activeUser?.id),
                    cachedPlaybackInfo: viewModel?.cachedPlaybackInfo,
                    preferredMediaSourceID: versionSelection.preferredSourceID(for: playItemMedia),
                    launchTrackPick: playOriginatedFromPlayButton ? playItemMedia.flatMap {
                        trackPick.resolved(for: $0, source: versionSelection.resolvedSource(for: $0))
                    } : nil,
                    localDownload: streamFromServer ? nil : playItem.flatMap { dependencies.downloadStore.completedItem($0.id) },
                    downloadStore: dependencies.downloadStore
                )
                .allowsHitTesting(false)
            }
        }
        .modifier(SeriesRatingAfterPlayback(session: session, isPlaying: showPlayer))
        // task(id:), NOT onChange: onChange only sees transitions, and on a cold launch the play
        // target can already be resolved when this view first renders (the deep-link resolver
        // waits for the session and fetches ahead of it), leaving nothing to transition to.
        .task(id: autoPlayTargetKey) {
            maybeAutoPlay()
            maybePendingPlay()
        }
        // upstream #250: the show page's Play target is a slim list entry, so Version and Audio &
        // Subtitles had nothing to offer there until its detail arrives. The view model caches it,
        // so the episode panel opening on the same episode does not fetch it again.
        .task(id: viewModel.flatMap { playTarget(vm: $0)?.id }) {
            guard let vm = viewModel, let target = playTarget(vm: vm), target.awaitsMediaDetail,
                  playTargetDetail?.id != target.id else { return }
            let detail = await vm.enrichedEpisode(for: target)
            if playTarget(vm: vm)?.id == detail.id, !detail.awaitsMediaDetail {
                playTargetDetail = detail
            }
        }
        // AE#579, see hdr10PlusProbeKey: asked for the episode on screen, once per version.
        .task(id: hdr10PlusProbeKey) {
            guard isShowingEpisode else { return }
            let episode = displayItem
            await dependencies.hdr10PlusProbeStore.probeIfNeeded(
                item: episode,
                sourceID: versionSelection.preferredSourceID(for: episode))
        }
        #if !os(tvOS)
        .sheet(item: $youTubeTrailer) { YouTubeTrailerSheet(trailer: $0) }
        #endif
        #if !os(iOS)
        .menuPresentation(item: $ratingPrompt) { prompt in
            RatingPickerSheet(
                rating: currentRating(for: prompt),
                tintColor: dependencies.appearancePreferences.effectiveTint
            ) { value in
                ratingPrompt = nil
                guard let vm = viewModel else { return }
                if prompt.itemID == vm.item.id {
                    Task { await vm.setRating(value) }
                } else if let episode = ratedEpisode(for: prompt, vm: vm) {
                    Task { await vm.setEpisodeRating(episode, rating: value) }
                }
            }
        }
        #endif
        .menuPresentation(item: $collectionTarget, panel: .plain) { target in
            CollectionPickerSheet(target: target) { collection in
                viewModel?.addedToCollection(collection, itemID: target.item.id)
            }
        }
        .menuPresentation(item: $metadataTarget, panel: .plain) { target in
            MetadataEditorSheet(model: target.model) { outcome in
                Task {
                    guard let fresh = await target.reload(after: outcome) else { return }
                    viewModel?.applyMetadataEdit(fresh)
                    if selectedEpisode?.id == target.id { selectedEpisode = fresh }
                    if playTargetDetail?.id == target.id { playTargetDetail = fresh }
                }
            }
        }
        .menuPresentation(item: $trackChoice) { choice in
            TrackPickerSheet(choice: choice) { trackPick = $0 }
        }
        .menuPresentation(item: $versionChoice) { choice in
            VersionPickerSheet(
                sources: choice.sources,
                tintColor: dependencies.appearancePreferences.effectiveTint,
                selectedID: choice.selectedID,
                order: dependencies.playbackPreferences.versionOrder
            ) { source in
                versionPick.choose(source, for: choice.item)
                versionChoice = nil
            }
        }
        .onChange(of: showPlayer) { _, isPlaying in
            if !isPlaying {
                // Restore focus to the control the user used (Play button vs episode card). Two-step write (nil then target) forces a real transition (same-value write is a no-op); DispatchQueue.main.async batches the second write into the same render cycle so no intermediate no-focus flash.
                if playOriginatedFromPlayButton {
                    playButtonFocused = false
                    DispatchQueue.main.async {
                        playButtonFocused = true
                    }
                } else if let ep = playItem {
                    // upstream #230: the stop already moved the page past this episode, so the card
                    // to come back to is the successor, the one Play now starts.
                    let targetID = episodeAdvance.flatMap { $0.from == ep.id ? $0.to : nil } ?? ep.id
                    // Scroll back to the episode row first, else modal-dismiss restoration + the nil-flicker transition leave the outer ScrollView pinned at the top.
                    if let proxy = episodeRowScrollProxy {
                        withAnimation(.easeInOut(duration: 0.3)) {
                            proxy.scrollTo("episodeRow", anchor: .top)
                        }
                    }
                    // The session may have walked several episodes past the card it was started
                    // from, and that card is the one the row is still parked on, so the target is
                    // off-row and unrendered. A focusedEpisodeID write for an unrendered card is a
                    // silent no-op, hence the same scroll-then-focus route the season bridge takes.
                    // The nil write first is the two-step that forces a real transition; its own
                    // effect on the aim is overwritten on the line below on purpose.
                    focusedEpisodeID = nil
                    episodeAim.sessionMoved(to: targetID)
                    returnFocusEpisodeID = targetID
                    pendingEpisodeFocusIsReturn = true
                    pendingEpisodeFocus = targetID
                    let target = targetID
                    deferOnMain(by: 0.6) {
                        LogTap.shared.note("[EpisodeRow] player_return target=\(target) focused=\(focusedEpisodeID ?? "nil")")
                    }
                }
                episodeRowFollowID = nil
                playItem = nil
                playOriginatedFromPlayButton = false
            }
        }
        // AppRouter bumps this on every deep-link arrival so a TopShelf tap on a different item tears down the active player session and surfaces the new detail sheet cleanly.
        .onChange(of: appState.requestPlayerDismissal) { _, _ in
            if showPlayer { showPlayer = false }
        }
        // The session switched episodes behind the modal (auto-advance, queue, season picker). Follow
        // it, else leaving the player drops the user back on the episode they STARTED three episodes
        // ago. Foreign series (a shuffle queue crossing shows) are not ours to display.
        .onReceive(NotificationCenter.default.publisher(for: .playerDidSwitchItem)) { note in
            guard let episode = note.userInfo?[PlayerItemSwitchKey.item] as? JellyfinItem,
                  episode.seriesId == item.id else { return }
            playItem = episode
            episodeOrigin.playerAdvanced(fromSeriesState: selectedEpisode == nil)
            selectedEpisode = episode
            // The row's memory still names the card the player was started from, ten auto-advances
            // ago. Move it along with the session, else every entry into the row (the return from
            // the player included) aims at the episode that was started rather than the one watched.
            episodeAim.sessionMoved(to: episode.id)
            // Moving the aim is not enough on its own: the row stays parked on the card the session
            // was started from, the new card sits off-row and unrendered, and the restore's scroll is
            // still in flight when its focus write lands, so a binge of more than a few episodes came
            // back on the start card. Scroll the row along now, while nobody is looking at it.
            episodeRowFollowID = episode.id
            // Rolled into the next season: its episode row has to be loaded or the focus restore on
            // dismiss has no card to land on.
            if let seasonID = episode.seasonId, viewModel?.selectedSeasonID != seasonID {
                Task { await viewModel?.loadEpisodes(seasonID: seasonID) }
            }
        }
        // The player continued on the item that replaced the one it was asked to play (a *arr upgrade
        // rewrote the file, so the library minted a new id). Swap the corpse out of the lists here, else
        // the next tap on that episode fails exactly the same way.
        .onReceive(NotificationCenter.default.publisher(for: .libraryItemDidReplace)) { note in
            guard let staleID = note.userInfo?[LibraryItemReplacementKey.staleID] as? String,
                  let replacement = note.userInfo?[LibraryItemReplacementKey.item] as? JellyfinItem,
                  replacement.seriesId == item.id else { return }
            viewModel?.applyItemReplacement(staleID: staleID, newItem: replacement)
            if playItem?.id == staleID { playItem = replacement }
            if selectedEpisode?.id == staleID { selectedEpisode = replacement }
        }
        // Posted once Jellyfin confirms the stop position. Patch resume position in place from the payload (race-free) across every in-memory holder including view-side selectedEpisode (issue #24). refreshResumePosition only reconciles played/next-up; the patch is re-applied after so a stale cached re-fetch can't regress the just-played position.
        .onReceive(NotificationCenter.default.publisher(for: .playbackProgressDidChange)) { note in
            if let server = note.userInfo?[PlaybackProgressKey.serverID] as? String, server != session.server?.id { return }
            if let user = note.userInfo?[PlaybackProgressKey.userID] as? String, user != sessionUserID { return }
            let itemID = note.userInfo?[PlaybackProgressKey.itemID] as? String
            let ticks = note.userInfo?[PlaybackProgressKey.positionTicks] as? Int64
            let seriesID = note.userInfo?[PlaybackProgressKey.seriesID] as? String
            Task { @MainActor in
                guard let vm = viewModel else { return }
                // Read before the patch, which turns a finish into "watched, no position", a state a
                // page opened on a watched episode is also in.
                let finished = finishedSelectedEpisode(itemID: itemID, ticks: ticks)
                let successor = await vm.handlePlaybackStop(
                    itemID: itemID, ticks: ticks, seriesID: seriesID,
                    patchView: { patchSelectedEpisodePosition(itemID: itemID, ticks: ticks) },
                    beforeRefresh: { await advancePastFinishedEpisode(finished) }
                )
                // After the refresh, which re-fetches the season it started on and would put that
                // list back over the one loaded here.
                if let seasonID = successor?.seasonId, viewModel?.selectedSeasonID != seasonID {
                    await viewModel?.loadEpisodes(seasonID: seasonID)
                }
                if let finished, let successor {
                    focusSuccessorCard(finished: finished, successor: successor)
                }
            }
        }
        .navigationDestination(item: $navigateToItem) { item in
            DetailRouterView(item: item)
                .detailCoverPush()
        }
        .navigationDestination(item: $navigateToPerson) { route in
            PersonDetailView(route: route)
                .detailCoverPush()
        }
        .navigationDestination(item: $navigateToSeerrRequest) { media in
            CatalogDetailView(media: media)
                .detailCoverPush()
        }
        .onAppear {
            if viewModel == nil, let userID = sessionUserID {
                selectedEpisode = initialEpisode
                viewModel = DetailViewModel(
                    item: item,
                    itemService: session.itemService,
                    imageService: dependencies.jellyfinImageService,
                    userID: userID,
                    libraryService: session.libraryService,
                    playbackService: session.playbackService,
                    seerrMediaService: catalogSimilarService,
                    ratingsService: ratingsService ?? (appState.isSeerrConnected ? catalogSimilarService : nil),
                    fetchExternalScores: ratingsService != nil,
                    initialEpisode: initialEpisode,
                    streamingQuality: { [dependencies] in dependencies.playbackPreferences.defaultStreamingQuality() }
                )
                Task {
                    await viewModel?.loadFullDetail()
                    updateBackdropURL()
                }
                // Episode deep-link paints with isLoading already false, so the false-transition that normally seeds the backdrop + pushes focus never fires; do both here.
                if initialEpisode != nil {
                    updateBackdropURL()
                    deferOnMain(by: 0.1) {
                        playButtonFocused = true
                    }
                }
            }
            // Open the animation gate once the cover's present transition has settled.
            deferOnMain(by: 0.35) { didSettleIn = true }
        }
        .onChange(of: viewModel?.isLoading) { _, _ in
            updateBackdropURL()
        }
        // Play is where a detail page opens, and HOW it gets there is the whole question
        // (upstream #146 round 2). It used to be a deferred `@FocusState` write once `isLoading`
        // flipped, which is a focus MOVE, and a move is what makes tvOS scroll the newly focused
        // control into its preferred place: about 180 pt above the bottom edge, against the 64 pt the
        // page reserves, which is the 116 pt the page was found resting at. `defaultFocus` is the
        // same destination without the move: it names where focus BELONGS when this subtree is first
        // evaluated, so there is no arrival to scroll to.
        //
        // It also explains why the defect came and went. A push racing the first focus evaluation is
        // either redundant or a move, depending on which lands first, and that is decided by how fast
        // the detail fetch returns.
        .defaultFocus($playButtonFocused, true)
        .onChange(of: selectedEpisode?.id) { _, newID in
            updateBackdropURL()
            // Episode lists are slim (no MediaStreams/MediaSources, or placeholder sources on a lazy server); on opening into episode mode pull full detail and swap in (same id) so the TechInfoBox and the version button see the real files.
            guard let newID, let vm = viewModel,
                  let episode = selectedEpisode, episode.id == newID,
                  episode.awaitsMediaDetail else { return }
            Task {
                let enriched = await vm.enrichedEpisode(for: episode)
                if selectedEpisode?.id == enriched.id {
                    selectedEpisode = enriched
                }
            }
        }
        .menuPresentation(isPresented: $isPresentingMoreDetails, panel: .plain) {
            let sourceID = versionSelection.preferredSourceID(for: displayItem)
            DetailMoreOverlay(
                title: dependencies.spoilerPolicy(userID: appState.activeUser?.id).displayName(of: displayItem),
                synopsis: isSynopsisVeiled ? nil : displayOverview,
                facts: TechFacts.resolve(item: displayItem, sourceID: sourceID,
                                         originalLanguageFallback: viewModel?.originalLanguage),
                genres: viewModel?.item.displayGenres ?? [],
                summary: titleDetailSummary(for: displayItem),
                versionLabel: TechFacts.versionSubtitle(for: displayItem, sourceID: sourceID),
                isPresented: $isPresentingMoreDetails
            )
        }
        .menuPresentation(isPresented: $isPresentingSeasonOverview, panel: .plain) {
            if let vm = viewModel, let season = vm.selectedSeason {
                DetailMoreOverlay(title: season.name, synopsis: seasonOverview(vm: vm),
                                  isPresented: $isPresentingSeasonOverview)
            }
        }
        .alert(
            viewModel?.isPlayed == true
                ? "detail.markUnwatched.confirm.title"
                : "detail.markWatched.confirm.title",
            isPresented: $isConfirmingPlayedChange,
            presenting: viewModel
        ) { vm in
            Button(vm.isPlayed ? "detail.markUnwatched" : "detail.markWatched") {
                Task { await vm.togglePlayed() }
            }
            Button("common.cancel", role: .cancel) {}
        } message: { vm in
            // No message rather than an invented one when the server sent no count: the title alone
            // still names the scope, and a number the client guessed at would be the one part of
            // this alert a viewer could not check.
            if let episodes = vm.item.recursiveItemCount, episodes > 0 {
                Text(
                    vm.isPlayed
                        ? "detail.markUnwatched.confirm.message \(episodes) \(vm.item.name)"
                        : "detail.markWatched.confirm.message \(episodes) \(vm.item.name)"
                )
            }
        }
        .menuPresentation(isPresented: $isPresentingDeleteSheet, panel: .plain, onDismiss: {
            if popAfterSheetDismiss {
                popAfterSheetDismiss = false
                dismiss()
            }
        }) {
            if let vm = viewModel { deletionSheet(vm: vm) }
        }
    }

    private func deletionSheet(vm: DetailViewModel) -> some View {
        let popDetail = dismiss
        return MediaDeletionSheet(
            mode: .series(
                itemID: vm.item.id,
                tmdbID: vm.item.tmdbID,
                title: vm.item.name,
                seasons: deletionSeasonOptions(from: vm.seasons)
            ),
            onConfirm: { request in
                let outcome = await DetailDeletion.run(
                    serverID: appState.activeServer?.id,
                    cascadedToArrStack: request.cascadeToArrStack && request.deleteEntireSeries,
                    popsWhenRemoved: request.deleteEntireSeries,
                    assumesPartialRemoval: !request.deleteEntireSeries,
                    pop: { popDetail() },
                    refreshAfterRemoval: {
                        // Seasons-only: refresh so deleted season tabs drop out instead of lingering until reopen.
                        await vm.refreshSeasons()
                        // The open episode panel is the view's own state, decoupled from the
                        // VM's next-up tracking refreshSeasons() just reconciled: if its
                        // season just went, Play would otherwise still read from a deleted
                        // episode (Audit 2026-09-25 BROWSE-7).
                        if let seasonID = selectedEpisode?.seasonId,
                           !vm.seasons.contains(where: { $0.id == seasonID }) {
                            selectedEpisode = nil
                        }
                    }
                ) {
                    if request.deleteEntireSeries {
                        try await dependencies.mediaDeletionService.deleteSeries(
                            itemID: vm.item.id,
                            tmdbID: vm.item.tmdbID,
                            cascadeToArrStack: request.cascadeToArrStack
                        )
                    } else {
                        try await dependencies.mediaDeletionService.deleteSeasons(
                            seasonItemIDs: request.seasonItemIDs,
                            cascadeToArrStack: false
                        )
                    }
                }
                // Partial: the series is gone, the warning stays up, the page follows the sheet out.
                if request.deleteEntireSeries, case .partialSuccess = outcome { popAfterSheetDismiss = true }
                return outcome
            }
        )
    }

    private func updateBackdropURL() {
        backdropURL = resolvedBackdropURL(maxWidth: ImageWidth.fullBleed)
        tallBackdropURL = resolvedBackdropURL(maxWidth: ImageWidth.tallHero)
    }

    private func resolvedBackdropURL(maxWidth: Int) -> URL? {
        // Always the series backdrop (higher-res than the per-episode thumbnail, and dodges corrupt episode thumbnails). On an episode deep-link the series stub has no backdrop tags yet, so fall back to the episode's parent-series tags (same image) to paint on the first frame.
        guard let viewModel else { return nil }
        if let url = viewModel.backdropURL(for: viewModel.item, maxWidth: maxWidth) {
            return url
        } else if let episode = selectedEpisode {
            // upstream #50: this fallback would otherwise take the episode's OWN backdrop first and
            // paint it full bleed. While veiled, go straight to the parent series art.
            return SpoilerReveal.isHidden(episode, dependencies: dependencies, appState: appState, surface: .artwork)
                ? dependencies.jellyfinImageService.parentBackdropURL(for: episode, maxWidth: maxWidth)
                : viewModel.backdropURL(for: episode, maxWidth: maxWidth)
        }
        return nil
    }

    /// The whole scrolling page. Extracted from `body` because the type checker gave up on it as one
    /// expression once the overlay took another argument, which is the usual signal that a SwiftUI
    /// body has grown past what it should hold. Same shape MovieDetailView already has.
    private func contentOverlay(vm: DetailViewModel) -> some View {
        let shown = displayItem
        let title = dependencies.spoilerPolicy(userID: appState.activeUser?.id).displayName(of: shown)
        let veiled = isSynopsisVeiled
        let revealSynopsis: (() -> Void)? = veiled ? { openMoreDetails() } : nil
        #if os(tvOS)
        // Re-evaluate the episode artwork rule even when the episode ID stays the same.
        let currentBackdrop = resolvedBackdropURL(maxWidth: ImageWidth.fullBleed)
        #else
        let currentBackdrop = backdropURL ?? vm.backdropURL(for: vm.item)
        #endif

        return TitleDetailPage(
            backdrop: currentBackdrop,
            portraitBackdrop: tallBackdropURL,
            poster: vm.seriesHeroPosterURL(for: vm.item, episode: initialEpisode),
            usesTVSectionBackdrop: true,
            genres: vm.item.displayGenres,
            certification: shown.officialRating ?? vm.item.officialRating,
            synopsis: displayOverview,
            synopsisIsPending: !vm.hasFullDetail,
            spoilerItem: shown,
            personalRating: isShowingEpisode ? nil : vm.rating,
            onMore: openMoreDetails
        ) {
            if isShowingEpisode {
                TitleDetailName(name: title)
            } else {
                DetailHeroLogo(viewModel: vm)
                    #if os(iOS)
                    .contextMenu {
                        if canDelete(vm.item) {
                            Button(role: .destructive) { isPresentingDeleteSheet = true } label: {
                                Label("detail.delete.button", systemImage: "trash")
                            }
                        }
                    }
                    #endif
            }
        } actions: {
            TitleDetailActions(centered: isPhonePortrait) {
                primaryActionButton(vm: vm)
            } secondary: {
                secondaryActionButtons(vm: vm)
            } trailing: {
                if !isShowingEpisode {
                    TitleWatchlistButton(item: vm.item, session: session, tmdbID: item.tmdbID, isReady: vm.hasFullDetail)
                        #if os(tvOS)
                        .focused($focusedAction, equals: .watchlist)
                        #endif
                }
                #if os(iOS)
                if !isShowingEpisode {
                    DetailReviewsButton(item: vm.item, hasFullDetail: vm.hasFullDetail,
                                        artworkGlass: .icon)
                }
                #elseif os(tvOS)
                if !isShowingEpisode {
                    DetailReviewsButton(item: vm.item, hasFullDetail: vm.hasFullDetail,
                                        artworkGlass: .icon, onDismiss: { focusedAction = .review }, legacyRating: vm.rating,
                                        onLegacyRating: { ratingPrompt = $0 })
                        .focused($focusedAction, equals: .review)
                    TVTitleLinkButton()
                        .focused($focusedAction, equals: .share)
                }
                #else
                EmptyView()
                #endif
            }
        } metadata: {
            titleMetadata(vm: vm)
        } sections: {
            ScrollViewReader { outerProxy in
                VStack(alignment: .leading, spacing: usesSeasonMenu ? 21 : 28) {
                    let choices = seasonChoices(vm)
                    let missing = selectedMissingSeason(in: choices, vm: vm)
                    if !choices.isEmpty {
                        seasonSection(vm: vm, choices: choices, missing: missing).id("episodeRow")
                            .onChange(of: vm.selectedSeasonID) { _, _ in selectedMissingNumber = nil }
                    } else if vm.isLoadingSeasons {
                        seasonSectionSkeleton(vm: vm).id("episodeRow")
                    }

                    if missing == nil, let season = vm.selectedSeason, !vm.selectedSeasonExtras.isEmpty {
                        TrailersAndExtrasRow(
                            localTrailers: [],
                            youTubeTrailers: [],
                            extras: vm.selectedSeasonExtras,
                            title: "detail.seasonExtras \(season.name)",
                            imageURLProvider: { dependencies.jellyfinImageService.episodeThumbnailURL(for: $0) },
                            fallbackURLProvider: { _ in vm.backdropURL(for: vm.item) },
                            onItemSelected: { playExtra($0) },
                            onYouTubeSelected: { _ in }
                        )
                        .id("seasonExtras-\(season.id)")
                    }

                    let hasSeasonSection = !choices.isEmpty || vm.isLoadingSeasons
                    let showsExtras = !isShowingEpisode && vm.hasTrailersOrExtras
                    if showsExtras {
                        TrailersAndExtrasRow(
                            localTrailers: vm.localTrailers,
                            youTubeTrailers: vm.remoteTrailers,
                            extras: vm.specialFeatures,
                            youTubeArtworkFallback: vm.backdropURL(for: vm.item),
                            imageURLProvider: { dependencies.jellyfinImageService.episodeThumbnailURL(for: $0) },
                            fallbackURLProvider: { _ in vm.backdropURL(for: vm.item) },
                            onItemSelected: { playExtra($0) },
                            onYouTubeSelected: { trailer in
                                #if !os(tvOS)
                                youTubeTrailer = trailer
                                #endif
                            }
                        )
                        .onFocusMoveUp(active: !hasSeasonSection) { playButtonFocused = true }
                    }

                    if !vm.similarItems.isEmpty {
                        HorizontalMediaRow(
                            title: "detail.similar", items: vm.similarItems,
                            imageURLProvider: { vm.posterURL(for: $0) },
                            onItemSelected: { navigateToItem = $0 }, cardStyle: .poster, presentation: .artworkOnly,
                            subtitle: "detail.title.similar.subtitle"
                        )
                        .onFocusMoveUp(active: !hasSeasonSection && !showsExtras) { playButtonFocused = true }
                    }

                    if !vm.catalogSimilar.isEmpty {
                        SeerrHorizontalMediaRow(title: "search.section.catalog", items: vm.catalogSimilar,
                                                onItemSelected: { navigateToSeerrRequest = $0 }, presentation: .artworkOnly,
                                                subtitle: "detail.title.catalogSimilar.subtitle")
                        .onFocusMoveUp(active: !hasSeasonSection && !showsExtras && vm.similarItems.isEmpty) {
                            playButtonFocused = true
                        }
                    }

                    if let people = vm.item.people, !people.isEmpty {
                        let cast = jellyfinCastMembers(from: people, imageService: dependencies.jellyfinImageService,
                                                       imageWidth: metrics.castImageWidth, serverID: vm.item.serverID,
                                                       directory: castDirectory,
                                                       profile: session.detailProfile(appState: appState))
                        MediaCastRow(members: cast, focusedID: $focusedCastID, subtitle: "detail.title.cast.subtitle",
                                     onSelect: { handlePersonTap($0) })
                            .onFocusMoveUp(active: !hasSeasonSection && !showsExtras && vm.similarItems.isEmpty
                                && vm.catalogSimilar.isEmpty) { playButtonFocused = true }
                            .onChange(of: focusedCastID) { _, newID in aimFirstCastEntry(at: newID, in: cast) }
                            .readsPersonDirectory(session: session, userID: sessionUserID) { castDirectory = $0 }
                    }

                    #if os(iOS) || os(tvOS)
                    if !isShowingEpisode {
                        TitleReviewsSection(item: vm.item, title: title, backdrop: vm.backdropURL(for: vm.item),
                                            poster: vm.heroPosterURL(for: vm.item))
                    }
                    #endif

                    TitleDetailAbout(title: title, isSeries: !isShowingEpisode, genres: vm.item.displayGenres,
                                     synopsis: veiled ? nil : displayOverview,
                                     information: TechFacts.informationRows(for: displayItem),
                                     ratings: RatingDisplay.resolve(item: shown,
                                        external: isShowingEpisode ? nil : vm.externalRatings,
                                        awaitingExternal: !isShowingEpisode && vm.isAwaitingExternalRatings),
                                     onReveal: revealSynopsis)

                }
                .onAppear { episodeRowScrollProxy = outerProxy }
            }
        }
        .modifier(TitleDetailLocalRating(item: isShowingEpisode ? nil : vm.item, session: session))
        #if os(iOS) || os(tvOS)
        .modifier(TitleDetailReviews(item: !isShowingEpisode && vm.hasFullDetail ? vm.item : nil, session: session))
        #endif
        #if os(tvOS)
        .modifier(TVEpisodeViewport { focusedEpisodeID != nil })
        #endif
        .modifier(EpisodeDetailsPresentation(selected: $episodeDetails))
        .transition(.opacity)
    }

    private func titleMetadata(vm: DetailViewModel) -> some View {
        let shown = displayItem
        let sourceID = versionSelection.preferredSourceID(for: shown)
        let badges = isShowingEpisode ? FormatBadgeRow.extras(
            for: shown, sourceID: sourceID,
            enabled: dependencies.appearancePreferences.showDetailBadges,
            carriesHDR10Plus: dependencies.hdr10PlusProbeStore.carriesHDR10Plus(item: shown, sourceID: sourceID)
        ) : []
        return ItemMetadataRow(
            item: shown, showRuntime: true, extras: isShowingEpisode ? [] : seasonCount(vm: vm), badges: badges,
            externalRatings: isShowingEpisode ? nil : vm.externalRatings,
            awaitingExternalRatings: !isShowingEpisode && vm.isAwaitingExternalRatings, compact: isPhonePortrait
        )
    }

    /// Trailers and extras are their own server items and always play from the start.
    private func playExtra(_ extra: JellyfinItem) {
        playItem = extra
        playFromBeginning = true
        playOriginatedFromPlayButton = false
        playMeasurement = PlayMeasurement()
        showPlayer = true
    }

    /// Season count as a metadata segment, and no segment at all when the server gave none: a row
    /// handed an EmptyView still counts it as a segment and puts a separator in front, which left
    /// the line ending on a dot with nothing behind it.
    private func seasonCount(vm: DetailViewModel) -> [AnyView] {
        guard let count = vm.item.childCount, count > 0 else { return [] }
        return [AnyView(Text("detail.seasonCount \(count)"))]
    }

    /// AE#579, the episode state only: the probe follows the episode on screen, and a series root
    /// has no file to open. Keyed on the resolved source, because an episode opened from Home or
    /// search arrives slim and only grows its media sources when the detail fetch lands.
    private var hdr10PlusProbeKey: String {
        guard isShowingEpisode else { return "-" }
        let item = displayItem
        let source = item.effectiveMediaSource(id: versionSelection.preferredSourceID(for: item))
        return [item.id, source?.id ?? "-"].joined(separator: "|")
    }

    /// displayItem, so the episode state asks about the episode: the policy ignores a series, which
    /// is what keeps a show's own synopsis visible while its episodes are veiled.
    private func openMoreDetails() {
        if isSynopsisVeiled {
            SpoilerReveal.reveal(displayItem, dependencies: dependencies, appState: appState)
        } else {
            isPresentingMoreDetails = true
        }
    }

    private var isSynopsisVeiled: Bool {
        SpoilerReveal.isHidden(displayItem, dependencies: dependencies, appState: appState)
    }

    // MARK: - Action Buttons

    private func primaryActionButton(vm: DetailViewModel) -> some View {
        let target = playTarget(vm: vm)
        let position = target.map { vm.effectiveState(of: $0).positionTicks }
        return GlassActionButton(
            title: playTitle(for: target, vm: vm),
            systemImage: "play.fill",
            isProminent: true,
            subtitle: playButtonSizingSubtitle(for: target, vm: vm),
            usesNeutralFill: true,
            artworkGlass: .play,
            replacementLabel: PlayActionState.buttonLabel(for: target, positionTicks: position, locale: locale),
            action: {
                let ep = playTarget(vm: vm)
                if let ep {
                    requestPlay(ep, fromBeginning: false, fromPlayButton: true)
                } else {
                    // Pressed while the target is still resolving: remember the intent instead of
                    // eating the press, the target-keyed task below launches it when it lands.
                    pendingPlayRequest = true
                }
            }
        )
        .focused($focusedAction, equals: .play)
        .focused($playButtonFocused)
    }

    // MARK: - Spoiler rule (upstream #50 follow-up)

    private func spoilerRuleTitle(_ rule: SpoilerSeriesRule) -> LocalizedStringKey {
        switch rule {
        case .hidden: "detail.spoiler.rule.hidden"
        case .shown: "detail.spoiler.rule.shown"
        case .standard: "detail.spoiler.rule.standard"
        }
    }

    private func spoilerRuleSymbol(_ rule: SpoilerSeriesRule) -> String {
        switch rule {
        case .hidden: "eye.slash"
        case .shown: "eye"
        case .standard: "gearshape"
        }
    }

    @ViewBuilder
    private func spoilerRuleMenu(seriesID: String) -> some View {
        let key = SpoilerPolicy.seriesKey(userID: appState.activeUser?.id ?? "", seriesID: seriesID)
        let current = dependencies.spoilerSeriesRules.rule(for: key)
        ForEach(SpoilerSeriesRule.allCases, id: \.self) { rule in
            Button {
                setSpoilerRule(rule, seriesID: seriesID)
            } label: {
                // Checkmark on the active rule, its own symbol otherwise: the menu has to show
                // where the show stands, not just what can be picked.
                Label(spoilerRuleTitle(rule), systemImage: rule == current ? "checkmark" : spoilerRuleSymbol(rule))
            }
        }
    }

    private func setSpoilerRule(_ rule: SpoilerSeriesRule, seriesID: String) {
        guard let userID = appState.activeUser?.id else { return }
        dependencies.spoilerSeriesRules.set(
            rule,
            for: SpoilerPolicy.seriesKey(userID: userID, seriesID: seriesID)
        )
    }

    @ViewBuilder
    private func secondaryActionButtons(vm: DetailViewModel) -> some View {
            // First after Play, same as movie detail: the version belongs to the episode Play would
            // start, so it rides with playTarget and disappears with it (upstream #139). On the show
            // page it appears once the target's detail lands (upstream #250).
            if let target = playTarget(vm: vm).map(mediaDetail(for:)),
               VersionSelection.isOffered(for: target) {
                let sources = target.selectableMediaSources
                GlassActionButton(
                    title: "detail.version.button",
                    systemImage: "film.stack",
                    subtitle: versionSelection.resolvedSource(for: target).map(sources.distinguishingLabel),
                    alwaysShowsLabel: VersionSelection.labelStaysOpen,
                    action: {
                        versionChoice = VersionPickerChoice(
                            item: target,
                            sources: sources,
                            selectedID: versionSelection.resolvedSource(for: target)?.id
                        )
                    }
                )
                .focused($focusedAction, equals: .version)
            }

            // The tracks of that same version (upstream #250).
            if let target = playTarget(vm: vm).map(mediaDetail(for:)),
               let source = versionSelection.resolvedSource(for: target),
               TrackPickSelection.isOffered(for: source) {
                GlassActionButton(
                    title: "detail.tracks.button",
                    systemImage: "captions.bubble",
                    subtitle: trackPick.pillSubtitle(for: target, source: source),
                    alwaysShowsLabel: VersionSelection.labelStaysOpen,
                    action: {
                        trackChoice = TrackPickerChoice(item: target, source: source, selection: trackPick)
                    }
                )
                .focused($focusedAction, equals: .tracks)
            }

            // Restart-from-beginning when the play target carries progress (button reads "Resume"), mirroring MovieDetailView. playTarget covers both series root and episode panel.
            if let target = playTarget(vm: vm),
               vm.effectiveState(of: target).positionTicks > 0 {
                GlassActionButton(
                    title: "detail.replay",
                    systemImage: "arrow.counterclockwise",
                    action: {
                        requestPlay(target, fromBeginning: true, fromPlayButton: true)
                    }
                )
                .focused($focusedAction, equals: .replay)
            }

            // One button in one slot for both directions (upstream #217), so it keeps its identity
            // and its focus across the switch and the round trip is a press each way.
            // `tv`, not `xmark` (upstream #146): the glyph said "close this panel" while the
            // label said "show the series", and only one of the two is what pressing it does.
            if isShowingEpisode || playTarget(vm: vm) != nil {
                GlassActionButton(
                    title: isShowingEpisode ? "detail.showSeries" : "detail.showEpisode",
                    systemImage: isShowingEpisode ? "tv" : "play.tv",
                    action: {
                        if isShowingEpisode {
                            closeEpisodeState()
                        } else if let target = playTarget(vm: vm) {
                            withAnimation(.easeInOut(duration: 0.3)) { selectedEpisode = target }
                            episodeOrigin.openedFromSeries()
                        }
                    }
                )
                .focused($focusedAction, equals: .goToShow)
            }

            #if !os(tvOS)
            if !isShowingEpisode, dependencies.downloadManager != nil {
                GlassActionButton(
                    title: "downloads.action.download",
                    systemImage: "arrow.down.circle",
                    action: {
                        downloadTarget = .series(vm.item, seasons: vm.seasons, selectedSeasonID: vm.selectedSeasonID)
                    }
                )
                .accessibilityIdentifier("downloads.series.open")
            }
            #endif

            if !isShowingEpisode {
                GlassActionButton(
                    title: vm.isFavorite ? "detail.unfavorite" : "detail.favorite",
                    systemImage: vm.isFavorite ? "heart.fill" : "heart",
                    action: { Task { await vm.toggleFavorite() } }
                )
                .focused($focusedAction, equals: .favorite)
            }

            if !isShowingEpisode {
                GlassActionButton(
                    title: vm.isPlayed ? "detail.markUnwatched" : "detail.markWatched",
                    systemImage: vm.isPlayed ? "checkmark.circle.fill" : "checkmark.circle",
                    action: { isConfirmingPlayedChange = true }
                )
                .focused($focusedAction, equals: .watched)
            }

            #if os(macOS)
            if !isShowingEpisode {
                GlassActionButton(
                    title: vm.rating == nil ? "detail.rate" : "detail.rating",
                    systemImage: vm.rating == nil ? "star" : "star.fill",
                    subtitle: vm.rating.map(RatingPickerSheet.label),
                    symbolColor: vm.rating != nil ? .yellow : nil,
                    action: { ratingPrompt = RatingPrompt(itemID: vm.item.id) }
                )
                .focused($focusedAction, equals: .rating)
            }
            #endif

            // Shows the EFFECTIVE state for this series, so a tap always reads as "do the other
            // thing"; the three explicit states live in the context menu.
            if !isShowingEpisode {
                let seriesID = vm.item.id
                let hidesNow = dependencies
                    .spoilerPolicy(userID: appState.activeUser?.id)
                    .effectiveHidesSeries(seriesID)
                GlassActionButton(
                    title: hidesNow ? "detail.spoiler.show" : "detail.spoiler.hide",
                    systemImage: hidesNow ? "eye" : "eye.slash",
                    action: { setSpoilerRule(hidesNow ? .shown : .hidden, seriesID: seriesID) }
                )
                .focused($focusedAction, equals: .spoiler)
                .contextMenu { spoilerRuleMenu(seriesID: seriesID) }
            }

            // Deliberately selectedEpisode, not playTarget: playTarget also resolves to an episode
            // while the panel is closed, so the series button would silently favorite an episode.
            if isShowingEpisode, let ep = selectedEpisode {
                GlassActionButton(
                    title: vm.isFavorite(ep) ? "detail.unfavorite" : "detail.favorite",
                    systemImage: vm.isFavorite(ep) ? "heart.fill" : "heart",
                    action: {
                        let target = !vm.isFavorite(ep)
                        Task { await vm.setEpisodeFavorite(ep, isFavorite: target) }
                    }
                )
                .focused($focusedAction, equals: .favorite)
            }

            if isShowingEpisode, let ep = selectedEpisode {
                GlassActionButton(
                    title: vm.isPlayed(ep) ? "detail.markUnwatched" : "detail.markWatched",
                    systemImage: vm.isPlayed(ep) ? "checkmark.circle.fill" : "checkmark.circle",
                    action: {
                        let target = !vm.isPlayed(ep)
                        Task { await vm.setEpisodePlayed(ep, isPlayed: target) }
                    }
                )
                .focused($focusedAction, equals: .watched)

                #if !os(iOS)
                GlassActionButton(
                    title: vm.rating(of: ep) == nil ? "detail.rate" : "detail.rating",
                    systemImage: vm.rating(of: ep) == nil ? "star" : "star.fill",
                    subtitle: vm.rating(of: ep).map(RatingPickerSheet.label),
                    symbolColor: vm.rating(of: ep) != nil ? .yellow : nil,
                    action: { ratingPrompt = RatingPrompt(itemID: ep.id) }
                )
                .focused($focusedAction, equals: .rating)
                #endif

                #if !os(tvOS)
                DownloadActionButton(item: ep, sourceID: versionSelection.preferredSourceID(for: ep), target: $downloadTarget)
                #endif
            }

            if !isShowingEpisode,
               appState.isSeerrConnected,
               let tmdbID = vm.item.tmdbID,
               shouldShowSeerrRequest(for: vm.item) {
                GlassActionButton(
                    title: "detail.requestInSeerr",
                    systemImage: "tray.and.arrow.down",
                    action: {
                        navigateToSeerrRequest = .stub(tmdbID: tmdbID, mediaType: .tv)
                    }
                )
                .focused($focusedAction, equals: .request)
            }

            if (vm.item.type == .movie || vm.item.type == .series),
               session.offersMetadataEditor(for: vm.item, activeUser: appState.activeUser) {
                GlassActionButton(title: "detail.collection.add", systemImage: "rectangle.stack.badge.plus") {
                    collectionTarget = CollectionPickerTarget(item: vm.item, collections: vm.containingCollections,
                                                              session: session, appState: appState,
                                                              registry: dependencies.sessionRegistry)
                }
                .focused($focusedAction, equals: .collection)
            }

            if session.offersMetadataEditor(for: displayItem, activeUser: appState.activeUser) {
                GlassActionButton(title: "metadata.title", systemImage: "square.and.pencil") {
                    metadataTarget = MetadataEditorTarget(item: displayItem, session: session, appState: appState,
                                                          registry: dependencies.sessionRegistry)
                }
                .focused($focusedAction, equals: .metadata)
            }

            #if !os(iOS)
            if !isShowingEpisode && canDelete(vm.item) {
                GlassActionButton(
                    title: "detail.delete.button",
                    systemImage: "trash",
                    isDestructive: true,
                    action: { isPresentingDeleteSheet = true }
                )
                .focused($focusedAction, equals: .delete)
            }
            #endif
    }

    #if !os(iOS)
    /// The rating the panel opens on: the series' own, or the episode's with this session's change applied.
    private func currentRating(for prompt: RatingPrompt) -> Double? {
        guard let vm = viewModel else { return nil }
        if prompt.itemID == vm.item.id { return vm.rating }
        return ratedEpisode(for: prompt, vm: vm).flatMap(vm.rating(of:))
    }

    private func ratedEpisode(for prompt: RatingPrompt, vm: DetailViewModel) -> JellyfinItem? {
        if let ep = selectedEpisode, ep.id == prompt.itemID { return ep }
        return vm.episodes.first { $0.id == prompt.itemID }
    }
    #endif

    /// Patch the open episode panel's resume position when the played item is selectedEpisode (issue #24). selectedEpisode lives on the view not the VM, and playTarget prioritises it, so applyPlaybackPosition can't reach it. No-op unless the id matches.
    private func patchSelectedEpisodePosition(itemID: String?, ticks: Int64?) {
        guard let itemID, let ticks,
              selectedEpisode?.id == itemID else { return }
        selectedEpisode?.setResumePosition(ticks)
    }

    /// The episode the page shows, when this stop finished it. A stop on any other item, or one short
    /// of the watched threshold, leaves the page where it is.
    private func finishedSelectedEpisode(itemID: String?, ticks: Int64?) -> JellyfinItem? {
        guard let itemID, let ticks, let episode = selectedEpisode,
              episode.id == itemID, episode.isFinished(byStopAt: ticks) else { return nil }
        return episode
    }

    /// upstream #230: the series state already moves on to next up after a finished episode, and the
    /// episode state kept offering Play Again on the one just watched. Move it to the next episode in
    /// disc order; after the last one there is none and Play Again stays.
    private func advancePastFinishedEpisode(_ finished: JellyfinItem?) async -> JellyfinItem? {
        guard let finished, let vm = viewModel,
              let next = await vm.successor(of: finished),
              // The player may have moved the page on its own while the lookup ran.
              selectedEpisode?.id == finished.id else { return nil }
        withAnimation(.easeInOut(duration: 0.3)) { selectedEpisode = next }
        episodeAim.sessionMoved(to: next.id)
        episodeAdvance = (from: finished.id, to: next.id)
        LogTap.shared.note("[EpisodeRow] advance from=\(finished.id) to=\(next.id) playTarget=\(playTarget(vm: vm)?.id ?? "nil")")
        return next
    }

    /// The player return already aimed focus at the finished episode's card before the stop moved the
    /// page on, so the ring and Play named the successor while focus sat on the old card or, once the
    /// row rebuilt under it, on nothing at all. Re-aim at the successor, after a season rollover has
    /// loaded its row. A return through Play keeps Play, which now starts the successor anyway.
    private func focusSuccessorCard(finished: JellyfinItem, successor: JellyfinItem) {
        guard !showPlayer,
              returnFocusEpisodeID == finished.id || returnFocusEpisodeID == successor.id,
              focusedEpisodeID == nil || focusedEpisodeID == finished.id,
              viewModel?.episodes.contains(where: { $0.id == successor.id }) == true else { return }
        returnFocusEpisodeID = successor.id
        LogTap.shared.note("[EpisodeRow] advance_refocus from=\(finished.id) to=\(successor.id)")
        pendingEpisodeFocusIsReturn = true
        pendingEpisodeFocus = successor.id
    }

    /// What the launcher reads versions from. The page's pills belong to its Play and Restart buttons,
    /// so an episode card keeps the list entry it always played, even the card of the same episode.
    private var playItemMedia: JellyfinItem? {
        guard let playItem else { return nil }
        return playOriginatedFromPlayButton ? mediaDetail(for: playItem) : playItem
    }

    /// `episode` with its files: the fetched detail of the show page's play target when that is the
    /// episode asked about, the episode itself otherwise. For versions and tracks only.
    private func mediaDetail(for episode: JellyfinItem) -> JellyfinItem {
        guard episode.awaitsMediaDetail, let detail = playTargetDetail, detail.id == episode.id else { return episode }
        return detail
    }

    /// The episode both described and started by the play button. A selected episode takes priority
    /// over the current episode, the Next Up result, and the first episode in the list.
    private func playTarget(vm: DetailViewModel) -> JellyfinItem? {
        if let selectedEpisode { return selectedEpisode }
        if let id = vm.currentEpisodeID,
           let match = vm.episodes.first(where: { $0.id == id }) {
            return match
        }
        if let next = vm.nextUpEpisode { return next }
        return vm.episodes.first
    }

    /// VoiceOver announces the action for the current episode's watch state.
    private func playTitle(for target: JellyfinItem?, vm: DetailViewModel) -> LocalizedStringKey {
        guard let target else { return "detail.play" }
        switch playState(for: target, vm: vm) {
        case .resume: return "detail.resume"
        case .again: return "detail.playAgain"
        case .fresh:
            let shorthand = episodeShorthand(for: target)
            return shorthand.isEmpty ? "detail.play" : "detail.play.episode.named \(shorthand)"
        }
    }

    /// Preserves the space previously occupied by the inline episode and remaining time.
    private func playButtonSizingSubtitle(for target: JellyfinItem?, vm: DetailViewModel) -> String? {
        guard let target else { return nil }
        guard playState(for: target, vm: vm) != .fresh || episodeShorthand(for: target).isEmpty else { return nil }

        var parts: [String] = []
        let episodeLabel = episodeShorthand(for: target)
        if !episodeLabel.isEmpty {
            parts.append(episodeLabel)
        }
        if vm.effectiveState(of: target).positionTicks > 0,
           let remaining = target.resumeRemainingTicks?.ticksToDurationDisplay {
            parts.append(remaining)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Leaving the episode state. One function because Menu and the Go to Show button have to do
    /// the same thing (upstream #146); on tvOS Menu used to dismiss the whole detail cover from here,
    /// so a viewer who opened an episode lost the show page to get out of it.
    private func closeEpisodeState() {
        withAnimation(.easeInOut(duration: 0.3)) { selectedEpisode = nil }
        episodeOrigin.returnedToSeries()
    }

    private func playState(for target: JellyfinItem, vm: DetailViewModel) -> PlayActionState {
        let state = vm.effectiveState(of: target)
        return PlayActionState.resolve(positionTicks: state.positionTicks, isPlayed: state.isPlayed)
    }

    private func episodeShorthand(for episode: JellyfinItem) -> String {
        EpisodeMetadataFormatter.seasonEpisode(season: episode.parentIndexNumber,
                                               episode: episode.indexNumber)
    }

    /// "Request in Seerr" only for series that may still grow (status "Continuing" vs "Ended"). Missing status stays permissive and shows the button.
    private func shouldShowSeerrRequest(for item: JellyfinItem) -> Bool {
        guard let status = item.status else { return true }
        return status == "Continuing"
    }

    /// Where a move down into the cast row lands; see `MovieDetailView.aimFirstCastEntry` for why the
    /// geometric landing is arbitrary here and why only the first entry is corrected.
    private func aimFirstCastEntry(at newID: String?, in cast: [CastMember]) {
        guard let newID, !castEntryAimed else { return }
        castEntryAimed = true
        guard let first = cast.first?.id, newID != first else { return }
        DispatchQueue.main.async { focusedCastID = first }
    }

    /// Resolve a cast member to a TMDB person id and open the person page; inert when the server has no TMDB id.
    /// The series id, not the selected episode's: TMDB credits a person on the show (upstream #143).
    private func handlePersonTap(_ member: CastMember) {
        navigateToPerson = PersonRoute(
            member: member,
            sourceTMDBID: viewModel?.item.tmdbID ?? item.tmdbID
        )
    }

    // MARK: - Season Section

    /// The selected season's synopsis, when the library has one. The box and the focus routing read the same accessor, so an up-move can never be aimed at a box that is not on screen.
    /// Metadata providers often copy the series plot onto a single season, and the panel above
    /// already carries that text, so a season overview equal to the series one counts as none.
    private func seasonOverview(vm: DetailViewModel) -> String? {
        guard let overview = vm.selectedSeason?.overview?.trimmingCharacters(in: .whitespacesAndNewlines),
              !overview.isEmpty,
              overview != vm.item.overview?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return overview
    }

    @ViewBuilder
    private func episodeContextMenu(_ episode: JellyfinItem, vm: DetailViewModel) -> some View {
        #if !os(tvOS)
        if SharedTitleLink.Episode(item: episode, seriesID: vm.item.id) != nil {
            TitleDetailShareButton(share: .init(item: vm.item, serverID: session.server?.id,
                hasFullDetail: vm.hasFullDetail, displayName: vm.item.name,
                poster: vm.posterURL(for: vm.item), episode: episode)) {
                Label("share.episode.action", systemImage: "square.and.arrow.up")
            }
        }
        #endif
        EpisodeMenu(episode: episode, vm: vm) { action in
            switch action {
            case .details:
                episodeDetails = vm.resolvedForPlayback(episode)
            case .playFromBeginning:
                requestPlay(episode, fromBeginning: true, fromPlayButton: false)
            #if os(iOS)
            case .streamFromServer:
                streamFromServer = true
                requestPlay(episode, fromBeginning: false, fromPlayButton: false)
            case .download(let detailed):
                downloadTarget = .item(detailed, sourceID: versionSelection.preferredSourceID(for: detailed))
            #else
            case .rate:
                ratingPrompt = RatingPrompt(itemID: episode.id)
            #endif
            }
        }
    }

    /// One card, built once, so the row and the long-press preview cannot drift apart.
    private func episodeCard(_ episode: JellyfinItem, vm: DetailViewModel) -> some View {
        EpisodeLandscapeCard(
            episode: episode,
            imageURL: dependencies.jellyfinImageService.episodeThumbnailURL(for: episode),
            isFocused: focusedEpisodeID == episode.id,
            isPlayed: vm.isPlayed(episode),
            isFavorite: vm.isFavorite(episode),
            justMarkedPlayed: vm.wasMarkedPlayedInSession(episode)
        )
    }

    /// Where a move down into the episode row lands. Every entry path (the focus bridge, the one-shot redirect below it, the return from the player) reads this one resolver so they cannot aim at different cards.
    private func episodeEntryTarget(vm: DetailViewModel) -> String? {
        episodeAim.target(in: vm.episodes.map(\.id), currentEpisodeID: vm.currentEpisodeID)
    }

    /// Up out of the episode row. It used to go straight to the season bar, which skipped the season synopsis sitting between the two (reachable downwards, unreachable upwards). Now the synopsis takes the first stop when there is one, and its own up-move carries on to the season bar.
    private func focusUpFromEpisodeRow(vm: DetailViewModel) {
        #if os(tvOS)
        deferOnMain(by: 0.03) { seasonMenuFocused = true }
        #else
        if seasonOverview(vm: vm) != nil {
            pendingSeasonOverviewFocus = true
        } else {
            // Deferred for the bridge's sake: a @FocusState write on the tick that just committed the bridge's own focus is swallowed.
            let target = vm.selectedSeasonID
            deferOnMain(by: 0.03) { focusedSeasonID = target }
        }
        #endif
    }

    private func seasonChoices(_ vm: DetailViewModel) -> [SeriesSeasonChoice] {
        let canRequest = vm.hasLoadedSeasons && appState.isSeerrConnected && catalogSimilarService != nil
        return SeriesSeasonChoice.merge(vm.seasons, catalog: canRequest ? vm.catalogSeries?.seasons ?? [] : [])
    }

    private func selectedMissingSeason(in choices: [SeriesSeasonChoice], vm: DetailViewModel) -> SeerrSeason? {
        if let n = selectedMissingNumber, let choice = choices.first(where: { $0.id == .catalog(n) }) {
            return choice.missing
        }
        if let current = vm.selectedSeason?.indexNumber {
            return choices.first(where: { $0.id == .catalog(current) })?.missing
        }
        return vm.seasons.isEmpty ? choices.first?.missing : nil
    }

    private func seasonSection(vm: DetailViewModel, choices: [SeriesSeasonChoice], missing: SeerrSeason?) -> some View {
        // .focusSection (at the bottom) keeps up/down inside the season+episode block, else a far-right episode's up-swipe bypasses the season bar and lands on the overview textbox; the onMoveCommand redirect then snaps to the selected tab.
        VStack(alignment: .leading, spacing: usesSeasonMenu ? 8 : 20) {
            if usesSeasonMenu {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .center, spacing: 12) {
                        seasonMenu(vm: vm, choices: choices, missing: missing)
                            #if os(tvOS)
                            .focused($seasonMenuFocused)
                            .onChange(of: seasonMenuFocused) { _, isFocused in
                                guard isFocused else { return }
                                lastFocusedArea = .season
                                episodesHadFocus = false
                                episodeRedirectDone = false
                            }
                            #endif
                        Spacer(minLength: 0)
                        if let missing, let show = vm.catalogSeries {
                            MissingSeasonRequest(vm: vm, show: show, season: missing,
                                                 seasons: choices.compactMap(\.missing))
                                .id(missing.seasonNumber)
                        } else {
                            allEpisodesLink(vm: vm)
                        }
                    }
                    if let missing {
                        if let overview = missing.overview, !overview.isEmpty {
                            Text(verbatim: overview).font(.callout).foregroundStyle(.secondary)
                                .lineLimit(4).padding(.top, 6)
                        }
                    } else {
                        Text("detail.title.episodes.subtitle").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, metrics.rowInset)
                #if os(tvOS)
                .focusSection()
                .onFocusMoveUp(active: seasonMenuFocused) { playButtonFocused = true }
                #endif
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(vm.seasons) { season in
                                SeasonTab(
                                    id: season.id,
                                    name: season.name,
                                    isSelected: vm.selectedSeasonID == season.id,
                                    focusedID: $focusedSeasonID,
                                    action: {
                                        // Don't reset the hero to series root here: flipping the short episode panel to the taller series panel while focus is on the season bar makes tvOS follow the tab and scroll the page down. "Serie anzeigen" resets the hero explicitly.
                                        Task { await vm.loadEpisodes(seasonID: season.id) }
                                    }
                                )
                                .id(season.id)
                                // Up out of the first section below the fold has to be REDIRECTED, not
                                // merely resolved, exactly as on the movie page. The secondaries are out
                                // of the focus engine while focus is not in the action row, so Play is
                                // the only candidate left, and from a tab past the row's width it is too
                                // far sideways for the engine to reach at all: the move simply does not
                                // happen, and the page is a dead end until the viewer walks back to the
                                // leftmost tab (upstream #146 round 2, reported on a device). On the tab
                                // and not on the block around it: an `onMoveCommand` out there would
                                // also catch the up-moves out of the episode row and the season
                                // synopsis, which have their own, nearer destinations.
                                .onFocusMoveUp(active: true) { playButtonFocused = true }
                                .contextMenu { seasonActions(season, vm: vm) }
                            }
                        }
                        // Focus scale 1.05 needs vertical slack or the halo clips against the scroll-view edges.
                        .padding(.horizontal, metrics.rowInset)
                        .padding(.vertical, 12)
                    }
                    .onChange(of: focusedSeasonID) { oldID, newID in
                        // Force focus back to the current season on entry from above (oldID nil), return from the episode row (episodesHadFocus), or fall-through.
                        let cameFromOutside = oldID == nil || episodesHadFocus
                        if cameFromOutside, let newID, newID != vm.selectedSeasonID {
                            let target = vm.selectedSeasonID
                            // Defer one runloop tick: a synchronous @FocusState write inside its own onChange is dropped on tvOS; DispatchQueue.main is honored, Task/Task.sleep hops are swallowed.
                            DispatchQueue.main.async {
                                focusedSeasonID = target
                            }
                        }
                        episodesHadFocus = false
                        if newID != nil {
                            lastFocusedArea = .season
                        }
                        if let focusedID = focusedSeasonID {
                            withAnimation { proxy.scrollTo(focusedID, anchor: .center) }
                        }
                        if newID != nil {
                            episodeRedirectDone = false
                        }
                    }
                    .onChange(of: vm.selectedSeasonID) { _, newID in
                        episodeRedirectDone = false
                        withAnimation { proxy.scrollTo(newID, anchor: .center) }
                    }
                }
            }

            #if os(macOS)
            allEpisodesLink(vm: vm).padding(.horizontal, metrics.rowInset)
            #endif

            // Season synopsis, same box as the series overview. Jellyfin fills Season.Overview from the
            // metadata provider, so it renders only where the library actually has one. Placed below the
            // bar (it describes the season the tabs just selected) and above the focus bridge, so an
            // up-swipe out of the episode row still hits the bridge first and its redirect is unchanged.
            if !usesSeasonMenu, let season = vm.selectedSeason, let seasonOverview = seasonOverview(vm: vm) {
                ExpandableTextBox(
                    text: seasonOverview,
                    spoilerItem: season,
                    // Carry on to the selected tab rather than whatever the geographic picker finds above.
                    onFocusMovedUp: {
                        let target = vm.selectedSeasonID
                        deferOnMain(by: 0.03) { focusedSeasonID = target }
                    },
                    // Reading the synopsis counts as coming from above, so the next down-move crosses the bridge into the episode row instead of being bounced back up here.
                    onFocusChanged: { focused in
                        if focused { lastFocusedArea = .season }
                    },
                    focusRequest: $pendingSeasonOverviewFocus
                )
                .padding(.horizontal, metrics.rowInset)
                // Starts where the first episode card would without a synopsis, below the hero's fade
                // rather than on it: the bridge and its gap (tvOS only) plus the episode row's own padding.
                #if os(tvOS)
                .padding(.top, 24 + 20 + 16)
                #else
                .padding(.top, 16)
                #endif
            }

            // Full-width invisible focus bridge between the season bar and episode row: an up-swipe from a far-right episode lands here before tvOS's picker continues up into the overview/tech-info cards, then redirects by which row the user came from on the next cycle.
            // Height 24pt: tvOS's geographic picker weights frame size on proximity ties and skips sub-10pt focusables near larger ones (1pt missed often, 8pt flaky on fast season-tab→down). 24pt is reliable.
            // tvOS only: touch has no focus picker to redirect, so on iOS the bridge is 24pt of dead
            // space plus two 20pt VStack gaps between the season block and the episode row.
            #if os(tvOS)
            if missing == nil && !vm.episodes.isEmpty {
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: 24)
                    .focusableSurface()
                    .focused($focusBridgeActive)
                    .onChange(of: focusBridgeActive) { _, active in
                        guard active else { return }
                        // FocusState writes need a defer past the tick committing the bridge's own focus or tvOS swallows them (season case). The episode case writes plain @State (pendingEpisodeFocus), not subject to the race, so it fires immediately (shaves the 30ms "fast press needs two clicks" latency).
                        let deferFocusWrite = { (work: @escaping @MainActor () -> Void) in
                            deferOnMain(by: 0.03, work)
                        }
                        switch lastFocusedArea {
                        case .episode:
                            focusUpFromEpisodeRow(vm: vm)
                        case .season:
                            if let target = episodeEntryTarget(vm: vm) {
                                // pendingEpisodeFocus is plain @State; the episode-row ScrollViewReader scrolls it into the LazyHStack then writes focusedEpisodeID.
                                pendingEpisodeFocus = target
                            }
                        case .none:
                            deferFocusWrite { seasonMenuFocused = true }
                        }
                    }
            }
            #endif

            if missing == nil && vm.episodes.isEmpty && vm.isLoadingEpisodes {
                episodeSkeletonRow(vm: vm)
            } else if missing == nil && !vm.episodes.isEmpty {
                ScrollViewReader { episodeProxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: episodeSpacing) {
                            #if os(iOS)
                            ForEach(vm.episodes) { episode in
                                mobileEpisode(episode, vm: vm)
                                    .id(episode.id)
                            }
                            #else
                            ForEach(vm.episodes) { episode in
                                VStack(alignment: .leading, spacing: episodeTextGap) {
                                    Button {
                                        requestPlay(episode, fromBeginning: false, fromPlayButton: false)
                                    } label: {
                                        episodeCard(episode, vm: vm)
                                    }
                                    #if os(tvOS)
                                    .buttonStyle(BareButtonStyle())
                                    .focusEffectDisabled()
                                    #else
                                    .buttonStyle(EpisodeCardButtonStyle())
                                    #endif
                                    .focused($focusedEpisodeID, equals: episode.id)
                                    // Prime the season-bar target before the up-move resolves, else tvOS's geographic picker skips the bar (far-right episode outside the tabs' span) and lands on the overview above.
                                    #if os(tvOS)
                                    .accessibilityIdentifier("series.episode.\(episode.indexNumber ?? 0)")
                                    .onMoveCommand { direction in
                                        if direction == .up {
                                            focusUpFromEpisodeRow(vm: vm)
                                        }
                                    }
                                    #endif
                                    // The system preview, deliberately: it snapshots the real view
                                    // in the real environment, so it carries the accent, the theme
                                    // and the page's own ground. A hand-built one is a second view
                                    // hierarchy outside all three, and it showed: default blue and a
                                    // grey platter (2026-09-14). What the snapshot cannot do is
                                    // reach outside the card's bounds, which is why the ring now
                                    // lives inside them (see EpisodeCardStroke.ringMargin).
                                    .contextMenu { episodeContextMenu(episode, vm: vm) }

                                    // A separate target below the still, even when both share their highlight.
                                    EpisodeSynopsisBox(
                                        episode: episode,
                                        text: episode.overview?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                                        stillFocused: focusedEpisodeID == episode.id, seriesRating: vm.item.officialRating
                                    )
                                }
                                #if !os(tvOS)
                                .background(Color.Theme.titleDetailCardFill, in: .rect(cornerRadius: 13))
                                #endif
                                .id(episode.id)
                            }
                            #endif
                        }
                        .padding(.horizontal, metrics.rowInset)
                        .padding(.vertical, episodeRowPadding)
                    }
                    .reportsEpisodeOverflow($episodeRowOverflows)
                    .scrollPosition($episodeRowPosition)
                    .onChange(of: vm.selectedSeasonID) { _, _ in
                        #if os(tvOS)
                        episodeRedirectDone = false
                        #endif
                        // Back to the row's own start, NOT scrollTo(first, anchor: .leading): that parks the
                        // first card's leading edge on the viewport edge, which eats the row inset and leaves
                        // the card flush against the screen edge (Vincent, 2026-08-17). The inset is padding
                        // on the LazyHStack, so only an edge scroll keeps it.
                        episodeRowPosition.scrollTo(edge: .leading)
                        deferOnMain(by: 0.15) {
                            scrollToCurrentEpisode(proxy: episodeProxy, vm: vm)
                        }
                    }
                    .onEpisodeFocusChange($focusedEpisodeID) { _, newID in
                        if newID != nil && !episodeRedirectDone {
                            episodeRedirectDone = true
                            if let target = episodeEntryTarget(vm: vm), newID != target {
                                focusedEpisodeID = target
                            }
                        }
                    }
                    .onChange(of: pendingEpisodeFocus) { _, target in
                        guard let target else { return }
                        // Scroll the target into the LazyHStack so its .focused modifier exists when we write focusedEpisodeID, else the write silently fails for an unrendered card (right-side 2-press case).
                        if pendingEpisodeFocusIsReturn {
                            // Back from the player the row can be many cards away. The focus write below
                            // lands 50 ms into a 0.2 s animation, the focus engine takes the scroll over and
                            // the row stopped short of the focused card, so it jumps there instead.
                            pendingEpisodeFocusIsReturn = false
                            episodeProxy.scrollTo(target, anchor: .center)
                        } else {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                episodeProxy.scrollTo(target, anchor: .center)
                            }
                        }
                        deferOnMain {
                            focusedEpisodeID = target
                            pendingEpisodeFocus = nil
                        }
                    }
                    // No animation: the row is behind the player, and an animated scroll is exactly
                    // what leaves the target unrendered for a moment.
                    .onChange(of: episodeRowFollowID) { _, target in
                        guard let target, vm.episodes.contains(where: { $0.id == target }) else { return }
                        episodeProxy.scrollTo(target, anchor: .center)
                    }
                    .onAppear {
                        scrollToCurrentEpisode(proxy: episodeProxy, vm: vm)
                    }
                }
            }
        }
        // The season picker is a Menu on tvOS. An observer attached only to
        // the alternative tab strip never sees the episode row gain focus.
        .onEpisodeFocusChange($focusedEpisodeID) { previous, current in
            if current != nil {
                episodesHadFocus = true
                lastFocusedArea = .episode
            } else if let previous {
                episodeAim.focusLeft(previous)
            }
        }
        .focusSectionCompat()
    }

    private var episodeSpacing: CGFloat {
        #if os(tvOS)
        TVEpisodeLayout.spacing
        #else
        hSizeClass == .compact ? metrics.itemSpacing : 24
        #endif
    }

    private var episodeTextGap: CGFloat {
        #if os(tvOS)
        TVEpisodeLayout.textGap
        #else
        2
        #endif
    }

    private var episodeRowPadding: CGFloat {
        #if os(tvOS)
        TVEpisodeLayout.rowPadding
        #else
        usesSeasonMenu ? 2 : 16
        #endif
    }

    private var usesSeasonMenu: Bool {
        #if os(iOS) || os(tvOS)
        true
        #else
        if let viewModel { return seasonChoices(viewModel).contains { $0.missing != nil } }
        return false
        #endif
    }

    @ViewBuilder
    private func allEpisodesLink(vm: DetailViewModel) -> some View {
        if episodeRowOverflows && !vm.episodes.isEmpty {
            AllEpisodesLink {
                SeasonEpisodeList(vm: vm, versionSelection: versionSelection)
                    .environment(\.serverSession, session)
            }
        }
    }

    #if os(iOS)
    private func mobileEpisode(_ episode: JellyfinItem, vm: DetailViewModel) -> some View {
        let policy = dependencies.spoilerPolicy(userID: appState.activeUser?.id)
        let isVeiled = policy.isHidden(episode, surface: .text)
        return MobileEpisodeTile(number: episode.indexNumber, title: policy.displayName(of: episode),
                                 synopsis: isVeiled ? nil : episode.overview,
                                 imageURL: dependencies.jellyfinImageService.episodeThumbnailURL(for: episode),
                                 fallbackURL: dependencies.jellyfinImageService.parentBackdropURL(for: episode),
                                 item: episode, runtime: episode.runTimeTicks.flatMap { $0 > 0 ? $0.ticksToDurationDisplay : nil },
                                 isPlayed: vm.isPlayed(episode), isFavorite: vm.isFavorite(episode),
                                 progress: vm.wasMarkedPlayedInSession(episode) ? nil :
                                     ResumeIndicator.fraction(playedPercentage: episode.userData?.playedPercentage,
                                                              playbackPositionTicks: episode.userData?.playbackPositionTicks),
                                 onSelect: { requestPlay(episode, fromBeginning: false, fromPlayButton: false) }) {
            Menu {
                episodeContextMenu(episode, vm: vm)
            } label: { MobileEpisodeMoreIcon().foregroundStyle(.primary) }
            .tint(.primary)
            .accessibilityLabel(Text("detail.episode.showDetails"))
        }
        .contextMenu { episodeContextMenu(episode, vm: vm) }
    }
    #endif

    private func seasonMenu(vm: DetailViewModel, choices: [SeriesSeasonChoice], missing: SeerrSeason?) -> some View {
        let selection = missing.map { SeriesSeasonChoice.ID.catalog($0.seasonNumber) }
            ?? vm.selectedSeasonID.map(SeriesSeasonChoice.ID.library)
        return Menu {
            Picker(
                selection: Binding(
                    get: { selection },
                    set: { id in
                        switch id {
                        case .catalog(let number):
                            selectedMissingNumber = number
                        case .library(let seasonID):
                            selectedMissingNumber = nil
                            if seasonID != vm.selectedSeasonID {
                                Task { await vm.loadEpisodes(seasonID: seasonID) }
                            }
                        case nil: break
                        }
                    }
                )
            ) {
                ForEach(choices) { choice in
                    if choice.missing != nil {
                        Label(choice.name, systemImage: "cloud").tag(Optional(choice.id))
                    } else {
                        Text(choice.name).tag(Optional(choice.id))
                    }
                }
            } label: {
                EmptyView()
            }
            .pickerStyle(.inline)

            if missing == nil, let season = vm.selectedSeason {
                Section(season.name) {
                    if seasonOverview(vm: vm) != nil {
                        Button("detail.title.seasonInfo", systemImage: "info.circle") { isPresentingSeasonOverview = true }
                    }
                    seasonActions(season, vm: vm)
                }
            }
        } label: {
            SeasonMenuLabel(name: choices.first { $0.id == selection }?.name ?? vm.selectedSeason?.name ?? "")
            #if os(tvOS)
            .padding(.horizontal, 18)
            .frame(minHeight: 52)
            .glassEffect(.regular, in: .capsule)
            #else
            .frame(minHeight: usesSeasonMenu ? 32 : 52)
            #endif
            .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        #if os(tvOS)
        .buttonStyle(GhostTileButtonStyle(cornerRadius: 26))
        #endif
        .tint(.primary)
        .accessibilityIdentifier("title-detail.season")
        .padding(.horizontal, usesSeasonMenu ? 0 : metrics.rowInset)
        .padding(.vertical, usesSeasonMenu ? 0 : 12)
    }

    @ViewBuilder
    private func seasonActions(_ season: JellyfinItem, vm: DetailViewModel) -> some View {
        Button {
            let target = !vm.isPlayed(season)
            Task { await vm.setSeasonPlayed(seasonID: season.id, isPlayed: target) }
        } label: {
            Label(
                vm.isPlayed(season) ? "detail.season.markUnwatched" : "detail.season.markWatched",
                systemImage: vm.isPlayed(season) ? "checkmark.circle.fill" : "checkmark.circle"
            )
        }
        #if os(iOS)
        if dependencies.downloadManager != nil {
            Button {
                downloadTarget = .season(
                    seriesID: vm.item.id, seasonID: season.id,
                    serverID: vm.item.serverID)
            } label: {
                Label("downloads.action.downloadSeason", systemImage: "arrow.down.circle")
            }
        }
        #endif
        Divider()
        // Reachable from the lower half of the page too. These set the
        // SERIES rule, which is what their titles say.
        spoilerRuleMenu(seriesID: vm.item.id)
    }

    @ViewBuilder
    /// Whole-section placeholder while getSeasons is in flight: skeleton season tabs above the episode skeleton row. Mirrors seasonSection's ScrollView/spacing/padding so the swap doesn't shift layout.
    private func seasonSectionSkeleton(vm: DetailViewModel) -> some View {
        VStack(alignment: .leading, spacing: usesSeasonMenu ? 8 : 20) {
            #if os(iOS) || os(tvOS)
            VStack(alignment: .leading, spacing: 4) {
                RoundedRectangle(cornerRadius: 5).fill(Color.Theme.surface).frame(width: 96, height: 22)
                RoundedRectangle(cornerRadius: 3).fill(Color.Theme.surface).frame(width: 132, height: 12)
            }
            .padding(.horizontal, metrics.rowInset)
            #else
            // Same horizontal ScrollView as the real season bar, and not just for the swap: six
            // fixed 110pt tabs measure 742pt with the insets, so a bare HStack reports that width
            // to the page even when the viewport proposes 402. The content column then takes 742,
            // and every sibling (glass panel, action row, hero logo) is drawn at that width and
            // clipped on both edges until the seasons land, roughly a second later. The action row
            // stops wrapping too, since it suddenly has 710pt to fill.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(0..<6, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color.Theme.surface)
                            .frame(width: 110, height: 52)
                    }
                }
                .padding(.horizontal, metrics.rowInset)
                .padding(.vertical, 12)
            }
            #endif

            episodeSkeletonRow(vm: vm)
        }
        .allowsHitTesting(false)
    }

    /// Shimmer row at the real card footprint so the layout doesn't jump on episode-land. Card count from the season's childCount, clamped to a sane span.
    private func episodeSkeletonRow(vm: DetailViewModel) -> some View {
        let seasonCount = vm.seasons.first(where: { $0.id == vm.selectedSeasonID })?.childCount
        let count = min(max(seasonCount ?? 6, 3), 10)
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: episodeSpacing) {
                ForEach(0..<count, id: \.self) { _ in
                    EpisodeSkeletonCard()
                }
            }
            .padding(.horizontal, metrics.rowInset)
            .padding(.vertical, episodeRowPadding)
        }
        .allowsHitTesting(false)
    }

    /// While a player session is up, the episode it is on wins over next-up: a session that rolled into
    /// the next season rebuilds or re-seats this row, and next-up still names the episode it was loaded with.
    private func scrollToCurrentEpisode(proxy: ScrollViewProxy, vm: DetailViewModel) {
        guard let currentID = episodeRowFollowID ?? vm.currentEpisodeID,
              vm.episodes.contains(where: { $0.id == currentID }) else { return }
        deferOnMain(by: 0.1) {
            withAnimation(.easeInOut(duration: 0.3)) {
                proxy.scrollTo(currentID, anchor: .center)
            }
        }
    }
}

private struct MissingSeasonRequest: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState

    let vm: DetailViewModel
    let show: SeerrTVDetail
    let season: SeerrSeason
    let seasons: [SeerrSeason]

    @State private var draft: SeerrRequestDraft?
    @State private var queueResult: String?
    @State private var showingResult = false

    private var number: Int { season.seasonNumber }

    var body: some View {
        Group {
            if let queued = dependencies.seerrQueue.queued(.tv, show.id).first(where: {
                $0.seasons?.contains(number) == true
            }) {
                Text(verbatim: QueueText.state(queued)).font(.subheadline.weight(.semibold))
                    .contextMenu { QueueActions(row: queued, queue: dependencies.seerrQueue) }
            } else if SeerrRequestDraft.isWorthRequesting(vm.missingSeasonStatus(number)) {
                CatalogSeasonRequestButton(action: prepareRequest)
            } else {
                Text(vm.missingSeasonStatus(number) == .processing ? "catalog.status.processing" : "catalog.seasons.pendingApproval")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            }
        }
        .observingSeerrQueue()
        .menuPresentation(item: $draft, panel: .plain, onDismiss: {
            showingResult = queueResult != nil
        }) { request in
            SeerrRequestSheet(
                draft: request,
                title: vm.item.name,
                subtitle: show.firstAirDate.map { String($0.prefix(4)) },
                posterPath: show.posterPath,
                status: vm.missingSeasonStatus,
                onSubmitted: { outcome in
                    draft = nil
                    switch outcome {
                    case .direct:
                        NotificationCenter.default.post(name: .seerrRequestsDidChange, object: nil)
                        Task { await vm.didRequestSeason(number) }
                    case .queue(let summary): queueResult = summary
                    }
                },
                onCancel: { draft = nil }
            )
        }
        .alert("queue.result", isPresented: $showingResult) {
            Button("common.ok", role: .cancel) { queueResult = nil }
        } message: { Text(verbatim: queueResult ?? "") }
    }

    private func prepareRequest() {
        let request = SeerrRequestDraft(mediaType: .tv, tmdbID: show.id)
        request.options.setRequester(appState.activeSeerrUser)
        let available = seasons.filter { SeerrRequestDraft.isWorthRequesting(vm.missingSeasonStatus($0.seasonNumber)) }
        guard available.contains(where: { $0.seasonNumber == number }) else { return }
        let allowPartial = dependencies.seerrQueue.snapshot?.partialRequestsEnabled != false
        request.prepareSeasons(available, preferredSeason: allowPartial ? number : nil)
        draft = request
    }
}
