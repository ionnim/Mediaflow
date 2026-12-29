import SwiftUI

enum MovieRelatedTitles {
    static func title(hasCollections: Bool) -> LocalizedStringKey {
        hasCollections ? "detail.title.collectionsAndSimilar" : "detail.similar"
    }

    static func subtitle(hasCollections: Bool, hasSimilar: Bool) -> LocalizedStringKey {
        guard hasCollections else { return "detail.title.similar.subtitle" }
        return hasSimilar ? "detail.title.collectionsAndSimilar.subtitle" : "detail.title.collections.subtitle"
    }

    /// Both results belong to the detail's Jellyfin session. The reverse lookup
    /// stamps its copies with the server ID, while Similar may return them unstamped.
    static func libraryItems(movieID: String, collections: [JellyfinItem], similar: [JellyfinItem]) -> [JellyfinItem] {
        var seen = Set([movieID])
        return (collections + similar).filter { seen.insert($0.id).inserted }
    }
}

struct MovieDetailView: View {
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.serverSession) private var serverSessionOverride
    #if os(tvOS)
    @Environment(\.tvHeroTrailerHandoff) private var heroTrailer
    #endif
    /// The item's own server in a combined Home, the active one otherwise (upstream #85).
    private var session: ServerSession { .forDetail(serverSessionOverride, dependencies) }
    private var sessionUserID: String? { session.detailUserID(appState: appState) }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    @State private var viewModel: DetailViewModel?
    @State private var navigateToSeries: JellyfinItem?
    @State private var navigateToItem: JellyfinItem?
    @State private var navigateToPerson: PersonRoute?
    @State private var castDirectory: PersonDirectory?
    /// Catalog similar row target; the series page has carried the same destination since the Seerr request button.
    @State private var navigateToSeerrRequest: SeerrMedia?
    @State private var popAfterSheetDismiss = false
    @State private var showPlayer = false
    @Environment(\.pendingHomePlay) private var pendingHomePlay
    @State private var playMeasurement: PlayMeasurement?
    @State private var playFromBeginning = false
    @State private var sharedStartSeconds: Int?
    /// upstream #81: the item whose download rung is being asked for.
    @State private var downloadTarget: DownloadTarget?
    /// upstream #81: one launch that streams a downloaded item instead of playing the file.
    @State private var streamFromServer = false
    @State private var versionChoice: VersionPickerChoice?
    /// Audio and subtitles picked for Play (upstream #250), read against the version Play starts.
    @State private var trackPick = TrackPickSelection()
    @State private var trackChoice: TrackPickerChoice?
    @State private var metadataTarget: MetadataEditorTarget?
    @State private var collectionTarget: CollectionPickerTarget?
    /// The completed movie waiting for the playback surface to close.
    @State private var ratingPromptAfterPlayer: RatingPrompt?
    @State private var reviewPromptAfterPlayback: RatingPrompt?
    #if !os(iOS)
    @State private var ratingPrompt: RatingPrompt?
    #endif
    /// Which version the page describes and Play starts; the viewer sets it from the version button (upstream #139).
    @State private var versionPick = VersionSelection()
    /// The pick under the profile's version order, read fresh so a changed setting applies at once.
    private var versionSelection: VersionSelection {
        versionPick.ordered(dependencies.playbackPreferences.versionOrder)
    }
    @State private var showExtra = false
    /// The local trailer or an Extras card (upstream #179); both are distinct server items played from the start.
    @State private var extraItem: JellyfinItem?
    @State private var isPresentingDeleteSheet: Bool = false
    @State private var isPresentingMoreDetails = false
    @FocusState private var playButtonFocused: Bool
    /// Which control in the action row holds focus, nil while focus is anywhere else on the page.
    /// The secondaries leave the focus engine for that time, so an up-move out of the content can
    /// only land on Play (upstream #53, and #146 once the overview box that used to answer this went
    /// away). See `DetailAction`.
    @FocusState private var focusedAction: DetailAction?
    /// Which cast card holds focus, for the row's entry aim (upstream #146 round 2).
    @FocusState private var focusedCastID: String?
    /// One-shot, so only the row's FIRST entry is aimed; after that it remembers where the viewer
    /// left it, the way every other row on tvOS does.
    @State private var castEntryAimed = false
    /// Delay the content fade until after the cover presentation has settled.
    @State private var didSettleIn = false

    let item: JellyfinItem
    /// TopShelf playAction: fire the primary play action once, as soon as full detail has settled.
    var autoPlay: Bool = false
    var autoPlayFromBeginning: Bool = false
    /// The version to stand on when the page opens: a version picked from another server's copy
    /// moves the whole page here, and the pick comes along (upstream #240).
    var initialSourceID: String? = nil
    var sharedSeconds: Int? = nil
    @State private var didAutoPlay = false
    /// The same film on the other combined servers, listed in the version menu (upstream #240).
    @State private var twins: [ServerTwin] = []
    var onSwitchToServerTwin: ((ServerTwin, MediaSource) -> Void)? = nil

    /// Whether this page offers deletion at all, and the item's own `CanDelete` is the whole answer
    /// wherever the server sent it (upstream #146). Jellyfin computes that field for THIS user from
    /// EnableContentDeletion OR the item's library being listed in EnableContentDeletionFromFolders,
    /// and `BaseItem.IsAuthorizedToDelete` never consults IsAdministrator. Keeping the account policy
    /// in front of it hid the trash can from precisely the setup the field exists for: a non-admin
    /// account granted deletion on one library. The policy remains the fallback for a response
    /// without the field, read from AppState.activeUser so a profile switch updates visibility.
    private func canDelete(_ item: JellyfinItem) -> Bool {
        guard session.allowsDelete else { return false }
        if let serverAnswer = item.canDelete { return serverAnswer }
        return appState.activeUser?.canDeleteContent == true
    }

    /// Seerr service for the catalog similar row, nil while the Catalog tab is hidden: switching it off is a parental measure (upstream #62), so the catalog has to be gone here as well, exactly as in Search and on person pages.
    private var catalogSimilarService: SeerrMediaServiceProtocol? {
        dependencies.appearancePreferences.isTabHidden(.catalog) ? nil : dependencies.seerrMediaService
    }

    private var titleMetadataService: SeerrMediaServiceProtocol? {
        appState.isSeerrConnected ? dependencies.seerrMediaService : nil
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

    var body: some View {
        ZStack {
            pageBackground.ignoresSafeArea()

            if let vm = viewModel, !vm.isLoading {
                contentView(vm: vm)
                    .transition(.opacity)
            } else {
                #if os(tvOS)
                // Keep Menu available while waiting for the first detail render.
                Button("") { dismiss() }
                    .opacity(0)
                #endif
            }
        }
        .animation(didSettleIn ? .easeInOut(duration: 0.25) : nil, value: viewModel?.isLoading)
        .titleDetailChrome(share: .init(
            item: viewModel?.item ?? item, serverID: session.server?.id,
            hasFullDetail: viewModel?.hasFullDetail == true,
            displayName: dependencies.spoilerPolicy(userID: appState.activeUser?.id).displayName(of: viewModel?.item ?? item),
            poster: viewModel?.posterURL(for: viewModel?.item ?? item),
            version: versionSelection.preferredSourceID(for: viewModel?.item ?? item)
        ))
        .sharedMoment(sharedSeconds, target: viewModel?.hasFullDetail == true ? viewModel?.item : nil) { seconds in
            sharedStartSeconds = seconds
            requestPlay(fromBeginning: seconds == 0)
        }
        .downloadRungDialog(target: $downloadTarget)
        .modifier(DetailPlaybackUpdates(model: viewModel, session: session, playing: showPlayer || showExtra))
        #if os(tvOS)
        .onChange(of: showPlayer || showExtra) { _, isPlaying in
            if isPlaying { heroTrailer?.stop() }
        }
        #endif
        .onDisappear { playMeasurement?.cancel() }
        .onChange(of: showPlayer) { _, isShowing in
            if !isShowing { playMeasurement?.cancel() }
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
                    item: showPlayer ? (viewModel.map { $0.resolvedForPlayback($0.item) } ?? item) : nil,
                    // A session mark means the server dropped the position; a download's own progress
                    // does not know that (audit review R-DET-2).
                    startFromBeginning: playFromBeginning || (viewModel?.wasMarkedPlayedInSession(viewModel?.item ?? item) ?? false),
                    sharedStartSeconds: sharedStartSeconds,
                    playbackService: session.playbackService,
                    itemService: session.itemService,
                    userID: userID,
                    preferences: dependencies.playbackPreferences,
                    trackMemory: dependencies.trackSelectionMemory,
                    spoilerPolicy: dependencies.spoilerPolicy(userID: appState.activeUser?.id),
                    cachedPlaybackInfo: viewModel?.cachedPlaybackInfo,
                    preferredMediaSourceID: versionSelection.preferredSourceID(for: viewModel?.item ?? item),
                    launchTrackPick: launchTrackPick,
                    localDownload: streamFromServer ? nil : dependencies.downloadStore.completedItem((viewModel?.item ?? item).id),
                    downloadStore: dependencies.downloadStore,
                    onFinishedMovie: ratingAfterPlayback(for: userID)
                )
                .allowsHitTesting(false)
            }
        }
        .overlay {
            if let userID = sessionUserID {
                PlayerLauncher(
                    isPresented: $showExtra,
                    item: showExtra ? extraItem : nil,
                    startFromBeginning: true,
                    playbackService: session.playbackService,
                    itemService: session.itemService,
                    userID: userID,
                    preferences: dependencies.playbackPreferences,
                    trackMemory: dependencies.trackSelectionMemory,
                    spoilerPolicy: dependencies.spoilerPolicy(userID: appState.activeUser?.id),
                    // Trailers and extras are distinct server items; the movie's
                    // cached PlaybackInfo does not apply to them.
                    cachedPlaybackInfo: nil
                )
                .allowsHitTesting(false)
            }
        }
        // task(id:), NOT onChange: onChange only sees transitions. On a cold launch the deep-link
        // resolver waits for the session and fetches the item first, so by the time this view
        // renders the detail can already be complete, and there is no transition left to observe.
        // task(id:) runs once for the initial value too.
        //
        // hasFullDetail, not isLoading: isLoading flips nil->false->true->false and that first
        // false precedes the detail round trip, so the autoplay would launch off the navigating
        // snapshot rather than the fetched item.
        .task(id: viewModel?.hasFullDetail) {
            guard autoPlay, !didAutoPlay, viewModel?.hasFullDetail == true else { return }
            didAutoPlay = true
            requestPlay(fromBeginning: autoPlayFromBeginning, pending: pendingHomePlay)
        }
        // AE#579. After the detail round trip, because the media sources it needs arrive with it,
        // and again when the viewer picks another version.
        .task(id: hdr10PlusProbeKey) {
            guard let item = viewModel?.item else { return }
            await dependencies.hdr10PlusProbeStore.probeIfNeeded(
                item: item,
                sourceID: versionSelection.preferredSourceID(for: item))
        }
        .task(id: twinLookupKey) {
            guard let item = viewModel?.item, viewModel?.hasFullDetail == true else { return }
            twins = await ServerTwins.find(for: item, pageServerID: session.server?.id, on: twinSources)
        }
        .task(id: viewModel?.item.id) {
            await viewModel?.loadContainingCollections(serverID: session.server?.id)
        }
        .menuPresentation(item: $collectionTarget, panel: .plain) { target in
            CollectionPickerSheet(target: target) { collection in
                viewModel?.addedToCollection(collection, itemID: target.item.id)
            }
        }
        .menuPresentation(item: $metadataTarget, panel: .plain) { target in
            MetadataEditorSheet(model: target.model) { outcome in
                Task {
                    if let fresh = await target.reload(after: outcome) {
                        viewModel?.applyMetadataEdit(fresh)
                    }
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
                order: dependencies.playbackPreferences.versionOrder,
                serverName: choice.serverName,
                twins: choice.twins,
                onSelectTwin: { twin, source in
                    versionChoice = nil
                    onSwitchToServerTwin?(twin, source)
                }
            ) { source in
                versionPick.choose(source, for: choice.item)
                versionChoice = nil
            }
        }
        .onChange(of: showExtra) { _, isPlaying in
            if !isPlaying {
                extraItem = nil
                deferOnMain(by: 0.1) { playButtonFocused = true }
            }
        }
        .onChange(of: showPlayer) { _, isPlaying in
            if isPlaying {
                ratingPromptAfterPlayer = nil
            } else {
                deferOnMain(by: 0.1) { playButtonFocused = true }
                presentRatingAfterPlayback()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .playerModalPresenceDidChange)) { _ in
            // UIKit can still be unwinding its presentation chain in viewDidDisappear.
            Task { @MainActor in presentRatingAfterPlayback() }
        }
        // The player continued on the item that replaced this one (a Radarr upgrade rewrote the file, so
        // the library minted a new id). Swap it in, else this screen keeps describing the file that is
        // gone and its Play button keeps launching into the dead id.
        .onReceive(NotificationCenter.default.publisher(for: .libraryItemDidReplace)) { note in
            guard let staleID = note.userInfo?[LibraryItemReplacementKey.staleID] as? String,
                  staleID == item.id,
                  let replacement = note.userInfo?[LibraryItemReplacementKey.item] as? JellyfinItem else { return }
            viewModel?.applyItemReplacement(staleID: staleID, newItem: replacement)
        }
        // Posted once Jellyfin confirms the stop position. Patch in place from the payload (race-free); refreshResumePosition only reconciles played/favorite, then the patch is re-applied so a stale cached re-fetch can't regress the just-played position (issue #24).
        .onReceive(NotificationCenter.default.publisher(for: .playbackProgressDidChange)) { note in
            if let server = note.userInfo?[PlaybackProgressKey.serverID] as? String, server != session.server?.id { return }
            if let user = note.userInfo?[PlaybackProgressKey.userID] as? String, user != sessionUserID { return }
            let itemID = note.userInfo?[PlaybackProgressKey.itemID] as? String
            let ticks = note.userInfo?[PlaybackProgressKey.positionTicks] as? Int64
            let seriesID = note.userInfo?[PlaybackProgressKey.seriesID] as? String
            Task { @MainActor in
                await viewModel?.handlePlaybackStop(itemID: itemID, ticks: ticks, seriesID: seriesID)
            }
        }
        // AppRouter bumps this on every deep-link arrival so a TopShelf tap on a different item tears down the active player session and surfaces the new detail sheet cleanly.
        .onChange(of: appState.requestPlayerDismissal) { _, _ in
            ratingPromptAfterPlayer = nil
            reviewPromptAfterPlayback = nil
            if showPlayer { showPlayer = false }
        }
        .onChange(of: appState.profileKey) { _, _ in
            ratingPromptAfterPlayer = nil
            reviewPromptAfterPlayback = nil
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
        .navigationDestination(item: $navigateToSeerrRequest) { media in
            CatalogDetailView(media: media)
                .detailCoverPush()
        }
        .navigationDestination(item: $navigateToItem) { item in
            DetailRouterView(item: item)
                .detailCoverPush()
        }
        .navigationDestination(item: $navigateToSeries) { series in
            SeriesDetailView(item: series)
                .hidesShellTabBar()
                .detailCoverPush()
        }
        .navigationDestination(item: $navigateToPerson) { route in
            PersonDetailView(route: route)
                .detailCoverPush()
        }
        .onAppear(perform: prepareDetailOnAppear)
        #if !os(iOS)
        .menuPresentation(item: $ratingPrompt) { prompt in
            RatingPickerSheet(
                rating: viewModel?.rating,
                tintColor: dependencies.appearancePreferences.effectiveTint,
                title: prompt.title
            ) { value in
                ratingPrompt = nil
                Task { await viewModel?.setRating(value) }
            }
        }
        #endif
        .menuPresentation(isPresented: $isPresentingMoreDetails, panel: .plain) {
            if let vm = viewModel {
                let sourceID = versionSelection.preferredSourceID(for: vm.item)
                DetailMoreOverlay(
                    title: dependencies.spoilerPolicy(userID: appState.activeUser?.id).displayName(of: vm.item),
                    synopsis: isSynopsisVeiled(vm: vm) ? nil : vm.item.overview,
                    facts: TechFacts.resolve(
                        item: vm.item, sourceID: sourceID,
                        carriesHDR10Plus: dependencies.hdr10PlusProbeStore.carriesHDR10Plus(item: vm.item, sourceID: sourceID),
                        originalLanguageFallback: vm.originalLanguage, movieFinances: vm.movieFinances
                    ),
                    genres: vm.item.displayGenres,
                    summary: titleDetailSummary(for: vm.item),
                    versionLabel: TechFacts.versionSubtitle(for: vm.item, sourceID: sourceID),
                    isPresented: $isPresentingMoreDetails
                )
            }
        }
        .menuPresentation(isPresented: $isPresentingDeleteSheet, panel: .plain, onDismiss: {
            if popAfterSheetDismiss {
                popAfterSheetDismiss = false
                dismiss()
            }
        }) {
            if let vm = viewModel {
                let popDetail = dismiss
                MediaDeletionSheet(
                    mode: .movie(
                        itemID: vm.item.id,
                        tmdbID: vm.item.tmdbID,
                        title: vm.item.name
                    ),
                    onConfirm: { request in
                        let outcome = await DetailDeletion.run(
                            serverID: appState.activeServer?.id,
                            cascadedToArrStack: request.cascadeToArrStack,
                            popsWhenRemoved: true,
                            pop: { popDetail() }
                        ) {
                            try await dependencies.mediaDeletionService.deleteMovie(
                                itemID: vm.item.id,
                                tmdbID: vm.item.tmdbID,
                                cascadeToArrStack: request.cascadeToArrStack
                            )
                        }
                        // Partial: the item is gone, the warning stays up, the page follows the sheet out.
                        if case .partialSuccess = outcome { popAfterSheetDismiss = true }
                        return outcome
                    }
                )
            }
        }
    }

    private func prepareDetailOnAppear() {
        if viewModel == nil {
            if let initialSourceID {
                versionPick.choose(sourceID: initialSourceID, forItemID: item.id)
            }
            if let userID = sessionUserID {
                let model = DetailViewModel(
                    item: item,
                    itemService: session.itemService,
                    imageService: dependencies.jellyfinImageService,
                    userID: userID,
                    libraryService: session.libraryService,
                    playbackService: session.playbackService,
                    seerrMediaService: catalogSimilarService,
                    ratingsService: titleMetadataService,
                    fetchExternalScores: dependencies.appearancePreferences.showCommunityRating
                        || dependencies.appearancePreferences.showCriticRating,
                    streamingQuality: { [dependencies] in dependencies.playbackPreferences.defaultStreamingQuality() }
                )
                viewModel = model
                Task { await model.loadFullDetail() }
            }
        }
        // Open the animation gate once the cover's present transition has settled.
        deferOnMain(by: 0.35) { didSettleIn = true }
    }

    private func contentView(vm: DetailViewModel) -> some View {
        let title = dependencies.spoilerPolicy(userID: appState.activeUser?.id).displayName(of: vm.item)
        let showsExtras = !vm.localTrailers.isEmpty || !vm.specialFeatures.isEmpty
        let related = vm.item.type == .movie ? MovieRelatedTitles.libraryItems(
            movieID: vm.item.id, collections: vm.containingCollections, similar: vm.similarItems
        ) : vm.similarItems
        let hasCollections = vm.item.type == .movie && !vm.containingCollections.isEmpty
        let hasRelated = !related.isEmpty
        return TitleDetailPage(
            backdrop: vm.backdropURL(for: vm.item),
            portraitBackdrop: vm.item.type == .movie ? vm.backdropURL(for: vm.item, maxWidth: ImageWidth.tallHero) : nil,
            poster: vm.heroPosterURL(for: vm.item),
            usesTVSectionBackdrop: vm.item.type == .movie,
            expandsMobileArtwork: vm.item.type == .movie,
            genres: vm.item.displayGenres,
            certification: vm.item.officialRating,
            synopsis: vm.item.overview,
            synopsisIsPending: !vm.hasFullDetail,
            spoilerItem: vm.item,
            personalRating: vm.rating,
            onMore: { openMoreDetails(vm: vm) }
        ) {
            DetailHeroLogo(viewModel: vm)
                #if os(iOS)
                .contextMenu {
                    if canDelete(vm.item), vm.item.type != .episode {
                        Button(role: .destructive) { isPresentingDeleteSheet = true } label: {
                            Label("detail.delete.button", systemImage: "trash")
                        }
                    }
                }
                #endif
        } actions: {
            TitleDetailActions(centered: isPhonePortrait) {
                primaryActionButton(vm: vm)
            } secondary: {
                secondaryActionButtons(vm: vm)
            } trailing: {
                TitleWatchlistButton(item: vm.item, session: session, tmdbID: item.tmdbID, isReady: vm.hasFullDetail)
                    #if os(tvOS)
                    .focused($focusedAction, equals: .watchlist)
                    #endif
                #if os(iOS)
                DetailReviewsButton(item: vm.item, hasFullDetail: vm.hasFullDetail,
                                    afterPlayback: $reviewPromptAfterPlayback, artworkGlass: .icon)
                #else
                DetailReviewsButton(item: vm.item, hasFullDetail: vm.hasFullDetail,
                                    afterPlayback: $reviewPromptAfterPlayback, artworkGlass: .icon,
                                    onDismiss: { focusedAction = .review }, legacyRating: vm.rating,
                                    onLegacyRating: { ratingPrompt = $0 })
                    .focused($focusedAction, equals: .review)
                #if os(tvOS)
                TVTitleLinkButton()
                    .focused($focusedAction, equals: .share)
                #endif
                #endif
            }
        } metadata: {
            ItemMetadataRow(item: vm.item, externalRatings: vm.externalRatings,
                            awaitingExternalRatings: vm.isAwaitingExternalRatings, compact: isPhonePortrait)
        } sections: {
            if showsExtras {
                extrasRow(vm: vm)
                    .onFocusMoveUp(active: true) { playButtonFocused = true }
            }

            if hasRelated {
                HorizontalMediaRow(
                    title: MovieRelatedTitles.title(hasCollections: hasCollections),
                    items: related,
                    imageURLProvider: { vm.posterURL(for: $0) },
                    onItemSelected: { navigateToItem = $0 },
                    cardStyle: .poster,
                    presentation: .artworkOnly,
                    subtitle: MovieRelatedTitles.subtitle(
                        hasCollections: hasCollections, hasSimilar: related.contains { $0.type != .boxSet }
                    )
                )
                .accessibilityIdentifier("movie.collectionsAndSimilar")
                .onFocusMoveUp(active: !showsExtras && related.count <= MobileBrowse.posterPreviewLimit) {
                    playButtonFocused = true
                }
            }

            if !vm.catalogSimilar.isEmpty {
                SeerrHorizontalMediaRow(title: "search.section.catalog", items: vm.catalogSimilar,
                                        onItemSelected: { navigateToSeerrRequest = $0 }, presentation: .artworkOnly,
                                        subtitle: "detail.title.catalogSimilar.subtitle")
                    .onFocusMoveUp(active: !showsExtras && !hasRelated) {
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
                    .onFocusMoveUp(active: !showsExtras && !hasRelated && vm.catalogSimilar.isEmpty) {
                        playButtonFocused = true
                    }
                    .onChange(of: focusedCastID) { _, newID in aimFirstCastEntry(at: newID, in: cast) }
                    .readsPersonDirectory(session: session, userID: sessionUserID) { castDirectory = $0 }
            }

            #if os(iOS) || os(tvOS)
            TitleReviewsSection(item: vm.item, title: title, backdrop: vm.backdropURL(for: vm.item),
                                poster: vm.heroPosterURL(for: vm.item))
            #endif

            TitleDetailAbout(title: title, isSeries: false, genres: vm.item.displayGenres,
                             synopsis: isSynopsisVeiled(vm: vm) ? nil : vm.item.overview,
                             information: TechFacts.informationRows(for: vm.item, movieFinances: vm.movieFinances),
                             ratings: RatingDisplay.resolve(
                                item: vm.item, external: vm.externalRatings, awaitingExternal: vm.isAwaitingExternalRatings
                             ), onReveal: isSynopsisVeiled(vm: vm) ? { openMoreDetails(vm: vm) } : nil)
        }
        .modifier(TitleDetailLocalRating(item: vm.item, session: session))
        .modifier(TitleDetailReviews(item: vm.hasFullDetail ? vm.item : nil, session: session))
    }

    /// The file the probe would open. Keyed on the resolved source rather than on `hasFullDetail`,
    /// because a page can render from a slim item that carries no media sources at all: the id only
    /// appears once the detail round trip has landed, and that is the moment there is something to
    /// ask about.
    /// Once per fetched item, and only while servers are combined.
    private var twinLookupKey: String {
        guard viewModel?.hasFullDetail == true, let item = viewModel?.item else { return "" }
        return "\(item.originKey)|\(dependencies.sessionRegistry.participantsRevision)"
    }

    /// Every combined server but this page's own, with the account that reads each one.
    private var twinSources: [TwinSource] {
        let participants = dependencies.sessionRegistry.participants
        guard participants.count > 1 else { return [] }
        return participants.compactMap { participant in
            guard let server = participant.server,
                  let userID = participant.isActive ? appState.activeUser?.id : participant.userID
            else { return nil }
            return TwinSource(serverID: server.id, serverName: server.name, userID: userID, itemService: participant.itemService)
        }
    }

    /// The page's track pick for the item Play hands the player, read against the version it starts.
    private var launchTrackPick: LaunchTrackPick? {
        let target = viewModel.map { $0.resolvedForPlayback($0.item) } ?? item
        return trackPick.resolved(for: target, source: versionSelection.resolvedSource(for: target))
    }

    /// The version in force, and its server once other servers' copies are on offer, since the
    /// same "4K" can then mean either one.

    private func versionButtonSubtitle(vm: DetailViewModel) -> String? {
        let sources = vm.item.selectableMediaSources
        let source = versionSelection.resolvedSource(for: vm.item)
        let label = sources.count > 1 ? source.map(sources.distinguishingLabel) : source?.resolutionLabel
        guard !twins.isEmpty, let name = session.server?.name else { return label }
        return [name, label].compactMap { $0 }.joined(separator: " · ")
    }

    private var hdr10PlusProbeKey: String {
        guard let item = viewModel?.item else { return "-" }
        let source = item.effectiveMediaSource(id: versionSelection.preferredSourceID(for: item))
        return [item.id, source?.id ?? "-"].joined(separator: "|")
    }

    /// Both readers respect the spoiler policy before showing the plot.
    private func openMoreDetails(vm: DetailViewModel) {
        if isSynopsisVeiled(vm: vm) {
            SpoilerReveal.reveal(vm.item, dependencies: dependencies, appState: appState)
        } else {
            isPresentingMoreDetails = true
        }
    }

    private func isSynopsisVeiled(vm: DetailViewModel) -> Bool {
        SpoilerReveal.isHidden(vm.item, dependencies: dependencies, appState: appState)
    }

    /// Frame grabs are 16:9. An extra without one borrows the page's own backdrop.
    private func extrasRow(vm: DetailViewModel) -> some View {
        TrailersAndExtrasRow(
            localTrailers: vm.localTrailers,
            youTubeTrailers: [],
            extras: vm.specialFeatures,
            imageURLProvider: { dependencies.jellyfinImageService.episodeThumbnailURL(for: $0) },
            fallbackURLProvider: { _ in vm.backdropURL(for: vm.item) },
            onItemSelected: { extra in
                extraItem = extra
                showExtra = true
            },
            onYouTubeSelected: { _ in }
        )
    }

    /// Play starts the version the page shows. It used to open the picker instead, which put a
    /// question between the viewer and every start and told nobody it was coming (upstream #139).
    private func requestPlay(fromBeginning: Bool, pending: PlayMeasurement? = nil) {
        playFromBeginning = fromBeginning
        playMeasurement = pending ?? PlayMeasurement()
        showPlayer = true
    }

    // MARK: - Action Buttons

    private func primaryActionButton(vm: DetailViewModel) -> some View {
        let state = vm.effectiveState(of: vm.item)
        return GlassActionButton(
            title: playButtonTitle(state: state),
            systemImage: "play.fill",
            isProminent: true,
            subtitle: state.positionTicks > 0 ? vm.item.resumeRemainingTicks?.ticksToDurationDisplay : nil,
            usesNeutralFill: true,
            artworkGlass: .play,
            replacementLabel: PlayActionState.buttonLabel(for: vm.item, positionTicks: state.positionTicks, locale: locale),
            action: {
                requestPlay(fromBeginning: false)
            }
        )
        .focused($focusedAction, equals: .play)
        .focused($playButtonFocused)
        #if os(iOS)
        .contextMenu {
            if hasProgress(vm: vm) {
                Button("detail.replay", systemImage: "arrow.counterclockwise") {
                    requestPlay(fromBeginning: true)
                }
            }
            if dependencies.downloadStore.completedItem(vm.item.id) != nil {
                Button("downloads.action.streamFromServer", systemImage: "network") {
                    streamFromServer = true
                    requestPlay(fromBeginning: false)
                }
            }
        }
        #endif
    }

    @ViewBuilder
    private func secondaryActionButtons(vm: DetailViewModel) -> some View {
            // First after Play: this is a play decision. Only a multi-source item grows it, so its
            // presence answers "does this have more than one version" before it is ever pressed
            // (upstream #139). Its label is the part of the version's name the others do not share,
            // since the shared start is what a truncation keeps (upstream #172).
            if VersionSelection.isOffered(for: vm.item) || !twins.isEmpty {
                let sources = vm.item.selectableMediaSources
                GlassActionButton(
                    title: "detail.version.button",
                    systemImage: "film.stack",
                    subtitle: versionButtonSubtitle(vm: vm),
                    alwaysShowsLabel: VersionSelection.labelStaysOpen,
                    action: {
                        versionChoice = VersionPickerChoice(
                            item: vm.item,
                            sources: sources,
                            selectedID: versionSelection.resolvedSource(for: vm.item)?.id,
                            serverName: session.server?.name,
                            twins: twins
                        )
                    }
                )
                .focused($focusedAction, equals: .version)
            }

            // Right after Version, because the tracks it lists are that version's (upstream #250).
            if let source = versionSelection.resolvedSource(for: vm.item),
               TrackPickSelection.isOffered(for: source) {
                GlassActionButton(
                    title: "detail.tracks.button",
                    systemImage: "captions.bubble",
                    subtitle: trackPick.pillSubtitle(for: vm.item, source: source),
                    alwaysShowsLabel: VersionSelection.labelStaysOpen,
                    action: {
                        trackChoice = TrackPickerChoice(item: vm.item, source: source, selection: trackPick)
                    }
                )
                .focused($focusedAction, equals: .tracks)
            }

            #if !os(iOS)
            if hasProgress(vm: vm) {
                GlassActionButton(
                    title: "detail.replay",
                    systemImage: "arrow.counterclockwise",
                    action: {
                        requestPlay(fromBeginning: true)
                    }
                )
                .focused($focusedAction, equals: .replay)
            }
            #endif

            if vm.item.type != .episode {
                GlassActionButton(
                    title: vm.isFavorite ? "detail.unfavorite" : "detail.favorite",
                    systemImage: vm.isFavorite ? "heart.fill" : "heart",
                    action: { Task { await vm.toggleFavorite() } }
                )
                .focused($focusedAction, equals: .favorite)
            }

            if vm.item.type == .episode, let seriesId = vm.item.seriesId {
                GlassActionButton(
                    title: "detail.showSeries",
                    systemImage: "tv",
                    action: {
                        navigateToSeries = JellyfinItem(
                            seriesStub: seriesId,
                            name: vm.item.seriesName ?? ""
                        )
                    }
                )
                .focused($focusedAction, equals: .goToShow)
            }

            // No "Request in Seerr" on movie detail: the movie is already in Jellyfin. The button stays on series detail for continuing shows.

            GlassActionButton(
                title: vm.isPlayed ? "detail.markUnwatched" : "detail.markWatched",
                systemImage: vm.isPlayed ? "checkmark.circle.fill" : "checkmark.circle",
                action: { Task { await vm.togglePlayed() } }
            )
            .focused($focusedAction, equals: .watched)

            #if !os(iOS)
            if vm.item.type != .movie {
                // Movies have a dedicated Reviews action, including its basic fallback.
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

            #if !os(tvOS)
            DownloadActionButton(item: vm.item, sourceID: versionSelection.preferredSourceID(for: vm.item), target: $downloadTarget)
            #endif

            if (vm.item.type == .movie || vm.item.type == .series),
               session.offersMetadataEditor(for: vm.item, activeUser: appState.activeUser) {
                GlassActionButton(title: "detail.collection.add", systemImage: "rectangle.stack.badge.plus") {
                    collectionTarget = CollectionPickerTarget(item: vm.item, collections: vm.containingCollections,
                                                              session: session, appState: appState,
                                                              registry: dependencies.sessionRegistry)
                }
                .focused($focusedAction, equals: .collection)
            }

            if session.offersMetadataEditor(for: vm.item, activeUser: appState.activeUser) {
                GlassActionButton(title: "metadata.title", systemImage: "square.and.pencil") {
                    metadataTarget = MetadataEditorTarget(item: vm.item, session: session, appState: appState,
                                                          registry: dependencies.sessionRegistry)
                }
                .focused($focusedAction, equals: .metadata)
            }

            #if !os(iOS)
            // Open the synopsis and technical details for the selected version.
            GlassActionButton(
                title: isSynopsisVeiled(vm: vm) ? "spoiler.reveal" : "detail.moreDetails",
                systemImage: isSynopsisVeiled(vm: vm) ? "eye.circle" : "info.circle",
                action: {
                    // One label, one meaning at a time. While the synopsis is veiled this is what
                    // lifts it, which is the job the focusable box below the fold used to do; the
                    // reader would otherwise be a way around the spoiler rule (upstream #50).
                    //
                    // `eye.circle`, not `eye`: the series row already carries a plain `eye` for the
                    // per-SERIES rule, and two identical glyphs in one row would be a one-off reveal
                    // and a standing setting wearing the same face. Circular, so it reads as this
                    // button in another state rather than as a different control.
                    openMoreDetails(vm: vm)
                }
            )
            .focused($focusedAction, equals: .moreDetails)

            // Episodes only reach here via DetailRouterView's no-parent-series fallback; per-episode deletion isn't supported (delete lives on series detail, matching SeriesDetailView's !isShowingEpisode guard).
            if canDelete(vm.item) && vm.item.type != .episode {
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

    // MARK: - Helpers

    private func ratingAfterPlayback(for userID: String) -> ((JellyfinItem) -> Void)? {
        guard item.type == .movie else { return nil }
        let serverID = session.server?.id
        let dismissal = appState.requestPlayerDismissal
        return { finished in
            guard session.server?.id == serverID, sessionUserID == userID,
                  appState.requestPlayerDismissal == dismissal,
                  dependencies.playbackPreferences.askForRatingAfterMovie else { return }
            ratingPromptAfterPlayer = RatingPrompt(itemID: finished.id, title: finished.name)
            presentRatingAfterPlayback()
        }
    }

    private func presentRatingAfterPlayback() {
        guard let prompt = ratingPromptAfterPlayer else { return }
        let playerGone = !showPlayer && !PlayerModalPresence.isPlayerActive
        #if os(iOS)
        // The review button can prepare during the fade. Its sheet waits for the window to close.
        guard playerGone || MobilePlayerCoordinator.shared.isClosing else { return }
        #else
        guard playerGone else { return }
        #endif
        ratingPromptAfterPlayer = nil
        guard viewModel?.item.id == prompt.itemID else { return }
        reviewPromptAfterPlayback = prompt
    }

    private func hasProgress(vm: DetailViewModel) -> Bool {
        vm.effectiveState(of: vm.item).positionTicks > 0
    }

    /// VoiceOver announces the action for the current watch state.
    private func playButtonTitle(state: DetailViewModel.EffectiveState) -> LocalizedStringKey {
        switch PlayActionState.resolve(positionTicks: state.positionTicks, isPlayed: state.isPlayed) {
        case .fresh: return "detail.play"
        case .resume: return "detail.resume"
        case .again: return "detail.playAgain"
        }
    }

    /// Open the person page. Jellyfin cast carries no TMDB id, so the page resolves one itself and
    /// gets this movie's id along for the same-name tie-break (upstream #143).
    /// Where a move down into the cast row lands. tvOS resolves it geometrically from the centre of
    /// whatever had focus, so an entry from a button halfway along the action row lands halfway along
    /// the cast row, and the column then travels on into Related (upstream #146 round 2). Nothing in
    /// the row has been visited at that point, so there is no remembered place to honour and the
    /// arbitrary one is simply arbitrary.
    ///
    /// Only the first entry is corrected. Redirecting every entry would also undo the row's own
    /// memory, so coming back up out of Related would lose the card the viewer was on, which is not
    /// what anyone asked for and not what tvOS does anywhere else.
    private func aimFirstCastEntry(at newID: String?, in cast: [CastMember]) {
        guard let newID, !castEntryAimed else { return }
        castEntryAimed = true
        guard let first = cast.first?.id, newID != first else { return }
        // A @FocusState write made synchronously inside its own onChange is dropped on tvOS; a hop
        // through the main queue is honoured (the season bar carries the same note).
        DispatchQueue.main.async { focusedCastID = first }
    }

    private func handlePersonTap(_ member: CastMember) {
        navigateToPerson = PersonRoute(
            member: member,
            sourceTMDBID: viewModel?.item.tmdbID ?? item.tmdbID
        )
    }
}
