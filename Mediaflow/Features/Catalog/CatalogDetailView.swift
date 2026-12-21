import SwiftUI

struct CatalogDetailView: View {
    let media: SeerrMedia
    let opensLibraryDetail: Bool
    private let onSeerrWatchlistChange: ((Bool) -> Void)?
    private let onKinopoiskMatch: ((KinopoiskCatalogReference) -> Void)?
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.verticalSizeClass) private var vSizeClass
    @State private var episodeRowOverflows = false
    #if os(tvOS)
    @Environment(\.returnToCatalogTab) private var returnToCatalogTab
    @Environment(\.tvCatalogPreview) private var catalogPreview
    @State private var episodeRowPosition = ScrollPosition()
    #endif

    @State private var movieDetail: SeerrMovieDetail?
    @State private var tvDetail: SeerrTVDetail?
    @State private var isLoading = true
    @State private var errorMessage: String?

    /// The request in the making: seasons, options, submit. Owned here so it survives the sheet being
    /// opened and closed again, and so the page can read `didSubmit` for its post-request CTA.
    @State private var draft: SeerrRequestDraft
    /// Withdrawing an existing request is the page's own action, not the draft's, and so is its error.
    @State private var showCancelRequestConfirm = false
    @State private var isCancellingRequest = false
    /// Admin re-send of a request whose Radarr/Sonarr handover failed (upstream #210).
    @State private var isRetryingRequest = false
    /// Error of the page's own request actions, withdraw and retry.
    @State private var requestActionError: String?

    /// Currently-viewed season; independent of the request set so the user can browse episodes without requesting.
    @State private var viewedSeasonNumber: Int?

    /// Jellyfin ground-truth reconcile of Seerr's cached availability. Seerr's mediaInfo.status stays "available" after a Radarr/Sonarr deletion until its ~6h availability-sync runs; Mediaflow is the Jellyfin client, so it cross-checks the library directly and overrides stale "available" with .deleted. .unknown = trust Seerr (no Jellyfin user, lookup failed, or Seerr never claimed availability).
    @State private var titlePresence: JellyfinPresence = .unknown
    /// Per-season episode-file presence in Jellyfin (seasonNumber -> hasFiles); nil until the reconcile runs for a present series. A Seerr-available season absent here (or false) was deleted server-side.
    @State private var jellyfinSeasonHasFiles: [Int: Bool]?

    /// Recommendations (falling back to similar), loaded in parallel with the detail so the screen paints first.
    @State private var recommendations: [SeerrMedia] = []
    @State private var showMoreDetails = false
    @State private var selectedEpisode: SeerrEpisode?
    @State private var selectedSeasonOverview: SeerrSeason?
    @State private var libraryItem: JellyfinItem?
    @State private var playLibraryItem: JellyfinItem?
    @State private var libraryTrailers: [JellyfinItem] = []
    @State private var selectedLocalTrailer: JellyfinItem?
    @State private var showLocalTrailer = false
    @State private var watchlistOverride: Bool?
    @State private var isUpdatingWatchlist = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var today = ReleaseDay()
    @State private var selectedTrailer: YouTubeTrailer?
    #if !os(tvOS)
    @State private var calendarSource: CatalogCalendarSource?
    #endif
    /// Rotten Tomatoes critics score, best-effort from Seerr's ratings endpoint; nil on older server / no RT data.
    @State private var rtCriticsScore: Int?
    @State private var imdbRating: Double?
    @State private var navigateToMedia: SeerrMedia?
    @State private var selectedCastMember: CastMember?
    @State private var castDirectory: PersonDirectory?
    /// TMDB collection this movie belongs to; nil for standalone movies and for every series (upstream #52).
    @State private var navigateToCollection: SeerrCollectionRef?

    /// The request sheet: seasons, options and the confirm, all in one panel (upstream #132).
    @State private var showRequestSheet = false
    @State private var queueResult: String?
    @State private var showQueueResult = false
    @State private var releaseMessage: String?

    /// First-screen focus. Seeded to `.request` once loaded so no focus lands below the fold and triggers an on-open auto-scroll (old tab-bar-stuck-hidden bug).
    @FocusState private var focusedField: DetailFocus?
    private enum DetailFocus: Hashable {
        case request, watchlist
        #if os(tvOS)
        case seasonPicker, requestSeason, episode(Int)
        #endif
    }

    init(media: SeerrMedia, opensLibraryDetail: Bool = false,
         onSeerrWatchlistChange: ((Bool) -> Void)? = nil,
         onKinopoiskMatch: ((KinopoiskCatalogReference) -> Void)? = nil) {
        self.media = media
        self.opensLibraryDetail = opensLibraryDetail
        self.onSeerrWatchlistChange = onSeerrWatchlistChange
        self.onKinopoiskMatch = onKinopoiskMatch
        _draft = State(initialValue: SeerrRequestDraft(mediaType: media.mediaType, tmdbID: media.id))
    }

    /// Result of the Jellyfin library cross-check. .unknown degrades to trusting Seerr; never a false .absent.
    private enum JellyfinPresence: Equatable { case unknown, present, absent }

    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }
    private var isPhonePortrait: Bool {
        #if os(iOS)
        hSizeClass == .compact && vSizeClass != .compact
        #else
        false
        #endif
    }

    var body: some View {
        Group {
            if let libraryItem, shouldOpenLibraryDetail {
                DetailRouterView(item: libraryItem)
            } else {
                #if os(iOS)
                if opensLibraryDetail, !isLoading, media.mediaType == .movie,
                   let download = dependencies.downloadStore.completedMovie(tmdbID: media.id, jellyfinItemID: linkedLibraryID) {
                    OfflineDetailView(item: download)
                } else {
                    catalogPage
                }
                #else
                catalogPage
                #endif
            }
        }
        .task { await load() }
        .observingSeerrQueue()
    }

    private var catalogPage: some View {
        content
        .background { pageBackground.ignoresSafeArea() }
        .titleDetailChrome(share: titleShare)
        .hidesShellTabBar()
        .navigationDestination(item: $navigateToMedia) { media in
            CatalogDetailView(media: media)
                .detailCoverPush()
        }
        .navigationDestination(item: $selectedCastMember) { member in
            PersonDetailView(personID: member.personID, jellyfinPersonID: member.jellyfinPersonID, personName: member.name)
                .detailCoverPush()
        }
        .navigationDestination(item: $navigateToCollection) { collection in
            collectionPage(collection).detailCoverPush()
        }
        .menuPresentation(isPresented: $showRequestSheet, panel: .plain, onDismiss: {
            showQueueResult = queueResult != nil
        }) {
            SeerrRequestSheet(
                draft: draft,
                title: displayTitle,
                subtitle: displayYear,
                status: { seasonStatus(number: $0) },
                onSubmitted: { outcome in
                    showRequestSheet = false
                    switch outcome {
                    case .direct: NotificationCenter.default.post(name: .seerrRequestsDidChange, object: nil)
                    case .queue(let summary): queueResult = summary
                    }
                    Task { await refreshDetailAfterRequest() }
                },
                onCancel: { showRequestSheet = false }
            )
        }
        .alert("queue.result", isPresented: $showQueueResult) {
            Button("common.ok", role: .cancel) { queueResult = nil }
        } message: { Text(verbatim: queueResult ?? "") }
        .alert("catalog.request.release.title", isPresented: Binding(
            get: { releaseMessage != nil },
            set: { if !$0 { releaseMessage = nil } }
        )) {
            Button("common.ok", role: .cancel) {}
        } message: {
            if let releaseMessage { Text(verbatim: releaseMessage) }
        }
        .detailDestination(item: $playLibraryItem) { item in
            DetailRouterView(item: item, autoPlay: true)
        }
        .overlay {
            if let userID = appState.activeUser?.id {
                PlayerLauncher(isPresented: $showLocalTrailer, item: showLocalTrailer ? selectedLocalTrailer : nil,
                               startFromBeginning: true, playbackService: dependencies.jellyfinPlaybackService,
                               itemService: dependencies.jellyfinItemService, userID: userID,
                               preferences: dependencies.playbackPreferences, trackMemory: dependencies.trackSelectionMemory,
                               spoilerPolicy: dependencies.spoilerPolicy(userID: userID))
                    .allowsHitTesting(false)
            }
        }
        .menuPresentation(isPresented: $showMoreDetails, panel: .plain) {
            DetailMoreOverlay(title: displayTitle, synopsis: overview, facts: detailFacts, genres: genreNames,
                              summary: [displayYear, runtimeLabel, metadataCertification].compactMap { $0 },
                              isPresented: $showMoreDetails)
        }
        .modifier(CatalogEpisodeInfo(selected: $selectedEpisode, season: viewedSeasonNumber ?? 1))
        .menuPresentation(item: $selectedSeasonOverview, panel: .plain) { season in
            DetailMoreOverlay(title: seasonLabel(season.seasonNumber), synopsis: season.overview,
                              isPresented: Binding(get: { selectedSeasonOverview != nil },
                                                   set: { if !$0 { selectedSeasonOverview = nil } }))
        }
        #if os(tvOS)
        .menuPresentation(item: $selectedTrailer) { trailer in
            TVLinkCodePanel(url: trailer.watchURL, title: "detail.trailer.openInYouTube", message: "detail.trailer.scan") {
                selectedTrailer = nil
            }
        }
        #else
        .sheet(item: $selectedTrailer) { YouTubeTrailerSheet(trailer: $0) }
        .sheet(item: $calendarSource) { source in
            ReleaseCalendarSheet(title: displayTitle, source: source, draft: draft, today: today)
        }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in today = ReleaseDay() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in today = ReleaseDay() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { today = ReleaseDay() } }
        .onChange(of: isLoading) { _, loading in
            // Focus the action button so nothing below the fold auto-scrolls; defer dodges the focus-commit race (as MovieDetailView).
            if loading == false {
                deferOnMain(by: 0.1) { focusedField = .request }
            }
        }
        .task(id: libraryItem?.originKey) { await loadLibraryTrailers() }
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            #if os(tvOS)
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .focusableSurface()
                .onExitCommand { dismiss() }
            #else
            Color.clear
            #endif
        } else if let errorMessage {
            errorState(message: errorMessage)
        } else {
            TitleDetailPage(
                backdrop: dependencies.seerrImageURLs.backdrop(path: backdropPath),
                portraitBackdrop: dependencies.seerrImageURLs.backdrop(path: backdropPath, size: .original),
                poster: dependencies.seerrImageURLs.poster(path: posterPath, size: .w780),
                usesTVSectionBackdrop: true,
                expandsMobileArtwork: media.mediaType == .movie,
                genres: genreNames,
                certification: metadataCertification,
                synopsis: overview,
                onMore: { showMoreDetails = true }
            ) {
                if let libraryItem {
                    ContentLogoTitle(itemID: libraryItem.id, logo: .from(imageTags: libraryItem.imageTags, hasFullDetail: true)) {
                        TitleDetailName(name: displayTitle)
                    }
                } else {
                    TitleDetailName(name: displayTitle)
                }
            } actions: {
                requestActionRow
            } metadata: {
                SeerrMetadataRow(rating: metadataRating, runtimeMinutes: metadataRuntime, year: displayYear,
                                 certification: metadataCertification, rtCriticsScore: rtCriticsScore,
                                 imdbRating: imdbRating, compact: isPhonePortrait, status: visibleStatus)
            } sections: {
                trailingBody
            }
            .modifier(TitleDetailLocalRating(item: libraryItem, session: dependencies.sessionRegistry.active))
            #if os(tvOS)
            .modifier(TVEpisodeViewport { episodeHasFocus })
            #endif
        }
    }

    private func errorState(message: String) -> some View {
        // tvOS Menu pops the nav level only with something focusable; a text-only error screen would exit the app instead. Retry/Back buttons claim focus and give a recovery path.
        VStack(spacing: 20) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: hSizeClass == .compact ? 32 : 40))
                .foregroundStyle(.secondary)
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 600)
            HStack(spacing: 16) {
                Button {
                    Task { await load() }
                } label: {
                    Text("home.retry")
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                }
                .buttonStyle(SettingsTileButtonStyle())
                Button {
                    dismiss()
                } label: {
                    Text("common.back")
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                }
                .buttonStyle(SettingsTileButtonStyle())
            }
        }
        .frame(maxWidth: .infinity)
        .screenContentInset()
    }

    // MARK: - Actions

    private var requestActionRow: some View {
        let source = CatalogCalendarSource(media: media, movie: movieReleases, series: tvDetail,
                                           loaded: draft.seasonDetails, today: today)
        #if os(tvOS)
        let layout = AnyLayout(HStackLayout(spacing: 20))
        #else
        let layout = source == nil ? AnyLayout(HStackLayout(spacing: 10))
            : AnyLayout(FlowLayout(alignment: .center, spacing: 10, balanced: true))
        #endif
        return VStack(alignment: isPhonePortrait ? .center : .leading, spacing: 8) {
            layout {
                if let libraryItem {
                    GlassActionButton(title: "detail.play", systemImage: "play.fill", isProminent: true,
                                      usesNeutralFill: true, artworkGlass: .play,
                                      action: { playLibraryItem = libraryItem })
                        .focused($focusedField, equals: .request)
                        #if os(tvOS)
                        .onFocusMoveUp(returnToCatalogTab)
                        #endif
                        .contextMenu {
                            Button("catalog.button.request", systemImage: "tray.and.arrow.down") { openRequestSheet() }
                        }
                } else {
                    GlassActionButton(
                        title: draft.didSubmit ? "catalog.request.sent" :
                            (media.mediaType == .movie && !dependencies.seerrQueue.queued(.movie, media.id).isEmpty
                             ? "queue.title" : "catalog.title.request"),
                        systemImage: draft.didSubmit ? "checkmark" : "tray.and.arrow.down",
                        isProminent: true,
                        usesNeutralFill: true,
                        artworkGlass: .labeled,
                        action: { if draft.didSubmit { dismiss() } else { openRequestSheet() } }
                    )
                    .focused($focusedField, equals: .request)
                    #if os(tvOS)
                    .accessibilityIdentifier("catalog.title.request")
                    .onFocusMoveUp(returnToCatalogTab)
                    #endif
                }
                TitleWatchlistButton(title: WatchlistTitle(catalog: media, name: displayTitle,
                                                           year: displayYear, posterPath: posterPath))
                    #if os(tvOS)
                    .focused($focusedField, equals: .watchlist)
                    .onFocusMoveUp(returnToCatalogTab)
                    #endif
                if let isWatchlisted {
                    Button { Task { await toggleWatchlist(isSaved: isWatchlisted) } } label: {
                        TitleDetailCircle(
                            symbol: isWatchlisted ? "star.fill" : "star",
                            diameter: TitleDetailCircle.actionDiameter,
                            symbolColor: isWatchlisted ? .yellow : .primary
                        )
                    }
                    #if os(tvOS)
                    .tvIconButtonStyle()
                    .onFocusMoveUp(returnToCatalogTab)
                    #elseif os(iOS)
                    .detailArtworkGlass()
                    #else
                    .catalogArtworkGlass(.circle)
                    #endif
                    .accessibilityIdentifier("catalog.title.watchlist")
                    .accessibilityLabel(Text(isWatchlisted ? "catalog.mobile.watchlist.remove" : "catalog.mobile.watchlist.add"))
                    .disabled(isUpdatingWatchlist)
                }
                #if os(tvOS)
                if let link = SharedTitleLink(catalog: media.mediaType == .tv ? .series : .movie, tmdbID: media.id) {
                    TVTitleLinkButton(catalogLink: link, showsCalendar: source != nil)
                        .onFocusMoveUp(returnToCatalogTab)
                }
                #else
                if let source {
                    GlassActionButton(title: "catalog.calendar.title", systemImage: "calendar.badge.plus",
                                      artworkGlass: .icon, symbolColor: .primary) {
                        calendarSource = source
                    }
                    .accessibilityIdentifier("catalog.title.calendar")
                    .help(Text("catalog.calendar.title"))
                }
                #endif
            }
            #if os(macOS)
            if let status = visibleStatus {
                SeerrStatusBadge(status: status)
            }
            #endif
            if let onKinopoiskMatch, let reference = kinopoiskReference {
                GlassActionButton(title: "settings.kinopoisk.catalogMatchAction", systemImage: "link", artworkGlass: .labeled) {
                    onKinopoiskMatch(reference)
                }
                .accessibilityIdentifier("kinopoisk.catalog.match")
            }
            if canRetryFailedRequests || !openRequests.isEmpty {
                FlowLayout(alignment: isPhonePortrait ? .center : .leading, spacing: 8) {
                    if canRetryFailedRequests {
                        GlassActionButton(title: "home.retry", systemImage: "arrow.clockwise", isLoading: isRetryingRequest,
                                          artworkGlass: .labeled,
                                          action: { Task { await retryFailedRequests() } })
                    }
                    if !openRequests.isEmpty {
                        GlassActionButton(title: "catalog.request.cancel", systemImage: "xmark.circle",
                                          isDestructive: true, isLoading: isCancellingRequest,
                                          artworkGlass: .labeled,
                                          action: { showCancelRequestConfirm = true })
                    }
                }
            }
            if showsFailedHint {
                Label("catalog.request.failed.hint", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let requestActionError {
                Text(requestActionError).font(.caption).foregroundStyle(.red)
            }
        }
        .confirmationDialog(
            "catalog.request.cancel.confirm.title",
            isPresented: $showCancelRequestConfirm,
            titleVisibility: .visible
        ) {
            Button(role: .destructive) {
                Task { await cancelOpenRequests() }
            } label: {
                Text("catalog.request.cancel.confirm.action")
            }
            Button(role: .cancel) { } label: {
                Text("common.cancel")
            }
        } message: {
            Text("catalog.request.cancel.confirm.message")
        }
    }

    private var kinopoiskReference: KinopoiskCatalogReference? {
        guard media.id > 0, movieDetail?.id == media.id || tvDetail?.id == media.id else { return nil }
        let externalIds = movieDetail?.externalIds ?? tvDetail?.externalIds
        let tvdb = (externalIds?.tvdbId).flatMap { $0 > 0 ? $0 : nil }
        let imdb = externalIds?.imdbId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return .init(tmdbId: media.id, series: media.mediaType == .tv, tvdbId: tvdb,
                     imdbId: imdb.flatMap { $0.isEmpty ? nil : $0 })
    }

    /// Open requests on the currently loaded detail; drives both the cancel action's visibility and what it deletes.
    private var openRequests: [SeerrRequest] {
        let info = movieDetail?.mediaInfo ?? tvDetail?.mediaInfo
        return (info?.requests ?? []).filter(\.isOpen)
    }

    /// Requests whose Radarr/Sonarr handover failed. Jellyseerr keeps no reason for it, the cause is only in its server log, so the page can say what happened and, for an admin, send them again.
    private var failedRequests: [SeerrRequest] {
        let info = movieDetail?.mediaInfo ?? tvDetail?.mediaInfo
        return (info?.requests ?? []).filter { $0.status == .failed }
    }

    /// A failure behind a title that has since arrived is history.
    private var showsFailedHint: Bool {
        !failedRequests.isEmpty && mediaStatus != .available
    }

    /// `POST /request/{id}/retry` needs MANAGE_REQUESTS, the same right the admin queue is gated on.
    private var canRetryFailedRequests: Bool {
        showsFailedHint && appState.activeSeerrUser?.canManageRequests == true
    }

    /// Re-sends every failed request; Jellyseerr flips each back to approved and hands it to Radarr/Sonarr again.
    private func retryFailedRequests() async {
        isRetryingRequest = true
        defer { isRetryingRequest = false }
        requestActionError = nil
        do {
            for request in failedRequests {
                try await dependencies.seerrRequestService.retryRequest(requestID: request.id)
            }
        } catch {
            requestActionError = ErrorText.user(for: error)
        }
        // Also after a partial failure: the requests already re-sent are approved now, and a second press on stale state would only earn a 409 for them.
        NotificationCenter.default.post(name: .seerrRequestsDidChange, object: nil)
        await refreshDetailAfterRequest()
    }

    /// Deletes every open request for this title, then refreshes so the chips drop their pipeline state.
    /// Jellyseerr rejects this with 403 for a user who may not touch the request; that message is surfaced rather than swallowed, since the row stays visible and the user would otherwise retry forever.
    private func cancelOpenRequests() async {
        isCancellingRequest = true
        defer { isCancellingRequest = false }
        requestActionError = nil
        do {
            for request in openRequests {
                try await dependencies.seerrRequestService.deleteRequest(requestID: request.id)
            }
            // My Requests / the admin queue hold their rows until told; without this the removed request sits in the list until an app restart.
            NotificationCenter.default.post(name: .seerrRequestsDidChange, object: nil)
            await refreshDetailAfterRequest()
        } catch {
            requestActionError = ErrorText.user(for: error)
        }
    }

    /// One button, one meaning: the sheet owns the season selection, the options and the confirm.
    /// It used to scroll the page to the season chips on the first press and submit on the second,
    /// which is what upstream #132 reported.
    private func openRequestSheet(seasonNumber: Int? = nil) {
        draft.movieReleaseDate = movieDetail?.releases?.earliestDownloadRelease
        if let block = draft.movieReleaseBlock {
            releaseMessage = ErrorText.user(for: block)
            return
        }
        draft.options.setRequester(appState.activeSeerrUser)
        if media.mediaType == .tv {
            guard let seasons = availableSeasons, !seasons.isEmpty else {
                releaseMessage = ErrorText.user(for: SeerrRequestError.seasonReleaseUnconfirmed)
                return
            }
            draft.prepareSeasons(seasons, preferredSeason: seasonNumber)
        }
        // A failure from a previous attempt is history the moment the sheet is opened again.
        draft.error = nil
        showRequestSheet = true
    }

    // MARK: - Trailing (scrolls below the fold)

    // Both the row and its full grid use the Radarr options already resolved for this movie.
    private func collectionPage(_ collection: SeerrCollectionRef) -> CatalogCollectionView {
        CatalogCollectionView(
            collection: collection,
            serviceDetails: draft.options.details,
            profileID: draft.options.profileID,
            rootFolder: draft.options.rootFolder,
            implicitOptions: draft.options.implicit
        )
    }

    @ViewBuilder
    private var relatedTitles: some View {
        let collection = media.mediaType == .movie ? movieDetail?.collection : nil
        if collection != nil || !recommendations.isEmpty {
            SeerrHorizontalMediaRow(
                title: MovieRelatedTitles.title(hasCollections: collection != nil), items: recommendations,
                onItemSelected: { navigateToMedia = $0 }, presentation: .artworkOnly,
                subtitle: MovieRelatedTitles.subtitle(
                    hasCollections: collection != nil, hasSimilar: !recommendations.isEmpty
                ),
                leadingCollection: collection.map { ref in
                    SeerrCollectionLink(collection: ref, open: { navigateToCollection = ref },
                                        destination: { collectionPage(ref) })
                }
            )
            .accessibilityIdentifier("catalog.collectionsAndSimilar")
        }
    }

    @ViewBuilder
    private var trailingBody: some View {
        if let seasons = availableSeasons, let selected = seasons.first(where: { $0.seasonNumber == viewedSeasonNumber }) {
            seasonSelection(seasons: seasons, selected: selected)
                #if os(tvOS)
                .id("episodeRow")
                #endif
        }
        let catalogTrailers = trailers
        if !catalogTrailers.isEmpty || !libraryTrailers.isEmpty {
            TrailersAndExtrasRow(localTrailers: libraryTrailers, youTubeTrailers: catalogTrailers, extras: [],
                                youTubeArtworkFallback: titleCardArtwork,
                                imageURLProvider: { dependencies.jellyfinImageService.episodeThumbnailURL(for: $0) },
                                fallbackURLProvider: { _ in titleCardArtwork },
                                onItemSelected: { item in
                                    selectedLocalTrailer = item
                                    showLocalTrailer = true
                                }, onYouTubeSelected: { trailer in
                                    #if os(tvOS)
                                    openURL(trailer.watchURL) { accepted in
                                        if !accepted { selectedTrailer = trailer }
                                    }
                                    #else
                                    selectedTrailer = trailer
                                    #endif
                                })
        }
        relatedTitles
        if !castMembers.isEmpty {
            MediaCastRow(members: castMembers, subtitle: "detail.title.cast.subtitle") { member in
                if member.personID != nil { selectedCastMember = member }
            }
            .readsPersonDirectory(session: dependencies.sessionRegistry.active, userID: appState.activeUser?.id) { castDirectory = $0 }
        }
        TitleDetailAbout(title: displayTitle, isSeries: media.mediaType == .tv, genres: genreNames,
                         synopsis: overview, information: detailInformation,
                         ratings: RatingDisplay.resolve(communityRating: nil, criticRating: nil,
                            external: ExternalRatings(tmdb: metadataRating, imdb: imdbRating, rottenTomatoes: rtCriticsScore),
                            awaitingExternal: false))
    }

    private func seasonSelection(seasons: [SeerrSeason], selected: SeerrSeason) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                #if os(iOS)
                requestSeasonButton(selected.seasonNumber)
                #endif
                Menu {
                    Picker("catalog.season", selection: Binding(
                        get: { selected.seasonNumber },
                        set: { number in
                            if let season = seasons.first(where: { $0.seasonNumber == number }) {
                                selectSeasonForViewing(season)
                            }
                        }
                    )) {
                        ForEach(seasons) { season in
                            Text(verbatim: seasonLabel(season.seasonNumber)).tag(season.seasonNumber)
                        }
                    }
                    if let overview = selected.overview, !overview.isEmpty {
                        Button("detail.title.seasonInfo", systemImage: "info.circle") { selectedSeasonOverview = selected }
                    }
                } label: {
                    SeasonMenuLabel(name: seasonLabel(selected.seasonNumber))
                        #if os(tvOS)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                        .contentShape(.capsule)
                        #endif
                }
                .menuOrder(.fixed)
                #if os(tvOS)
                .menuStyle(.button)
                .buttonStyle(GlassButtonStyle(contentColor: .primary, artworkGlass: .labeled))
                .focusEffectDisabled()
                .environment(\.colorScheme, .dark)
                .accessibilityIdentifier("catalog.title.seasonPicker")
                .focused($focusedField, equals: .seasonPicker)
                #else
                .tint(.primary)
                .accessibilityIdentifier("catalog.title.seasonPicker")
                #endif

                #if !os(iOS)
                requestSeasonButton(selected.seasonNumber)
                #endif
                if episodeRowOverflows, let episodes = draft.seasonDetails[selected.seasonNumber]?.episodes, !episodes.isEmpty {
                    Spacer(minLength: 0)
                    AllEpisodesLink {
                        CatalogEpisodeList(season: selected.seasonNumber, episodes: episodes, fallbackArtwork: titleCardArtwork)
                    }
                }
            }
            .padding(.horizontal, metrics.rowInset)
            #if os(tvOS)
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()
            #endif
            Text("detail.title.episodes.subtitle")
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, metrics.rowInset)
            seasonDetailBlock(season: selected)
        }
    }

    @ViewBuilder
    private func requestSeasonButton(_ seasonNumber: Int) -> some View {
        if let item = dependencies.seerrQueue.queued(.tv, media.id).first(where: { $0.seasons?.contains(seasonNumber) == true }) {
            Text(verbatim: QueueText.state(item)).font(.subheadline.weight(.semibold))
                .contextMenu { QueueActions(row: item, queue: dependencies.seerrQueue) }
        } else if SeerrRequestDraft.isWorthRequesting(seasonStatus(number: seasonNumber)) {
            #if os(tvOS)
            GlassActionButton(title: "catalog.title.requestSeason", systemImage: "plus", artworkGlass: .labeled) {
                openRequestSheet(seasonNumber: seasonNumber)
            }
            .environment(\.colorScheme, .dark)
            .accessibilityIdentifier("catalog.title.requestSeason")
            .focused($focusedField, equals: .requestSeason)
            .onMoveCommand { direction in
                if direction == .down { focusFirstEpisode(seasonNumber: seasonNumber) }
            }
            #else
            Button {
                openRequestSheet(seasonNumber: seasonNumber)
            } label: {
                ViewThatFits(in: .horizontal) {
                    Label("catalog.title.requestSeason", systemImage: "plus").fixedSize()
                    Image(systemName: "plus")
                }
                .font(.subheadline.weight(.medium))
                .foregroundOnAccent()
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .accessibilityLabel(Text("catalog.title.requestSeason"))
            #endif
        }
    }

    #if os(tvOS)
    private var episodeHasFocus: Bool {
        if case .episode = focusedField { return true }
        return false
    }
    #endif

    private var episodeSpacing: CGFloat {
        #if os(tvOS)
        TVEpisodeLayout.spacing
        #else
        hSizeClass == .compact ? metrics.itemSpacing : 24
        #endif
    }

    @ViewBuilder
    private func seasonDetailBlock(season: SeerrSeason) -> some View {
        let n = season.seasonNumber
        let episodes = draft.seasonDetails[n]?.episodes
        let isLoading = draft.isLoadingSeasonDetail(n)

        VStack(alignment: .leading, spacing: 12) {
            if isLoading && (episodes?.isEmpty ?? true) {
                #if os(tvOS)
                EpisodeSkeletonCard().padding(.vertical, TVEpisodeLayout.rowPadding)
                    .padding(.horizontal, metrics.rowInset)
                #else
                Color.clear
                    .frame(height: SeerrEpisodeCard.size(
                        compact: hSizeClass == .compact,
                        cardScale: dependencies.appearancePreferences.cardScale
                    ).height + (hSizeClass == .compact ? 58 : 40))
                #endif
            } else if let episodes, !episodes.isEmpty {
                #if !os(iOS)
                let fallbackArtwork = titleCardArtwork
                #endif
                #if os(tvOS)
                let status = seasonStatus(number: n)
                #endif
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: episodeSpacing) {
                        #if os(iOS)
                        ForEach(episodes) { mobileEpisode($0) }
                        #else
                        ForEach(episodes) { episode in
                            #if os(tvOS)
                            Button {
                                selectedEpisode = episode
                            } label: {
                                SeerrEpisodeCard(episode: episode, fallbackArtwork: fallbackArtwork,
                                                 isFocused: focusedField == .episode(episode.id),
                                                 seriesRating: metadataCertification)
                            }
                            .buttonStyle(BareButtonStyle())
                            .focusEffectDisabled()
                            .accessibilityIdentifier("catalog.title.episode.\(episode.episodeNumber)")
                            .focused($focusedField, equals: .episode(episode.id))
                            .onFocusMoveUp(active: true) {
                                let target: DetailFocus = SeerrRequestDraft.isWorthRequesting(status) ? .requestSeason : .seasonPicker
                                deferOnMain(by: 0.03) { focusedField = target }
                            }
                            #else
                            FocusableCard(action: { selectedEpisode = episode }, exposesButtonSemantics: true) { focused in
                                SeerrEpisodeCard(episode: episode, fallbackArtwork: fallbackArtwork,
                                                 isFocused: focused)
                            }
                            #endif
                        }
                        #endif
                    }
                    .padding(.horizontal, metrics.rowInset)
                    #if os(tvOS)
                    .padding(.vertical, TVEpisodeLayout.rowPadding)
                    #elseif !os(iOS)
                    .padding(.top, 16)
                    .padding(.bottom, 24)
                    #endif
                }
                .reportsEpisodeOverflow($episodeRowOverflows)
                .focusSectionCompat()
                #if os(tvOS)
                .scrollPosition($episodeRowPosition)
                #else
                .id(n)
                #endif
            } else if !isLoading {
                Text("catalog.seasons.noEpisodes")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, metrics.rowInset)
            }
        }
    }

    #if os(tvOS)
    private func focusFirstEpisode(seasonNumber: Int) {
        guard let first = draft.seasonDetails[seasonNumber]?.episodes?.first else { return }
        // A far-right card may have left episode 01 outside the lazy row's rendered area.
        episodeRowPosition.scrollTo(edge: .leading)
        deferOnMain {
            guard viewedSeasonNumber == seasonNumber else { return }
            focusedField = .episode(first.id)
        }
    }
    #endif

    #if os(iOS)
    private func mobileEpisode(_ episode: SeerrEpisode) -> some View {
        let select = { selectedEpisode = episode }
        return MobileEpisodeTile(number: episode.episodeNumber, title: episode.name ?? episodeLabel(episode.episodeNumber),
                                 synopsis: episode.overview,
                                 imageURL: dependencies.seerrImageURLs.episodeStill(path: episode.stillPath),
                                 fallbackURL: titleCardArtwork,
                                 airDate: TechFacts.premiereText(episode.airDate),
                                 runtime: episode.durationText,
                                 onSelect: select) {
            Button(action: select) { MobileEpisodeMoreIcon() }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("detail.episode.showDetails"))
        }
    }
    #endif

    private func seasonLabel(_ number: Int) -> String {
        String(localized: "detail.title.season \(number)")
    }

    private func selectSeasonForViewing(_ season: SeerrSeason) {
        let n = season.seasonNumber
        viewedSeasonNumber = n
        #if os(tvOS)
        episodeRowPosition.scrollTo(edge: .leading)
        #endif
        Task { await loadSeasonEpisodes(seasonNumber: n) }
    }

    private func loadSeasonEpisodes(seasonNumber: Int) async {
        await draft.loadSeasonDetail(seasonNumber, service: dependencies.seerrMediaService)
    }

    // MARK: - Derived

    private var displayTitle: String {
        movieDetail?.title ?? tvDetail?.name ?? media.displayTitle
    }

    private var displayYear: String? {
        movieDetail?.displayYear ?? tvDetail?.displayYear ?? media.displayYear
    }

    private var overview: String? {
        movieDetail?.overview ?? tvDetail?.overview ?? media.overview
    }

    private var genres: [SeerrGenre] {
        movieDetail?.genres ?? tvDetail?.genres ?? []
    }

    private var genreNames: [String] { GenreFilter.displayNames(genres.map(\.name)) }

    private var titleCardArtwork: URL? {
        let images = dependencies.seerrImageURLs
        return images.backdrop(path: backdropPath, size: .covering(ImageWidth.wideCard)) ?? images.poster(path: posterPath)
    }

    private var trailers: [YouTubeTrailer] {
        // Hide links during the library check too. A confirmed deletion overrides stale availability.
        guard libraryItem == nil, titlePresence == .absent || !hasLibraryMatch else { return [] }
        return SeerrRelatedVideo.trailers(movieDetail?.relatedVideos ?? tvDetail?.relatedVideos ?? [])
    }

    private func loadLibraryTrailers() async {
        libraryTrailers = []
        guard let item = libraryItem, item.type == .movie, item.localTrailerCount != 0,
              let profile = appState.profileKey else { return }
        let trailers = try? await dependencies.jellyfinItemService.getLocalTrailers(userID: profile.userID, itemID: item.id)
        guard !Task.isCancelled, appState.profileKey == profile, libraryItem?.originKey == item.originKey else { return }
        libraryTrailers = trailers ?? []
    }

    private var isWatchlisted: Bool? {
        watchlistOverride ?? movieDetail?.onUserWatchlist ?? tvDetail?.onUserWatchlist
    }

    private func toggleWatchlist(isSaved: Bool) async {
        let profile = appState.profileKey
        let seerrUserID = appState.activeSeerrUser?.id
        let seerrServerID = appState.activeSeerrServer?.id
        guard !isUpdatingWatchlist, let seerrUserID, let seerrServerID else { return }
        isUpdatingWatchlist = true
        defer { isUpdatingWatchlist = false }
        requestActionError = nil

        do {
            try await dependencies.seerrDiscoverService.setWatchlisted(media, saved: !isSaved)
            guard appState.profileKey == profile, appState.activeSeerrUser?.id == seerrUserID,
                  appState.activeSeerrServer?.id == seerrServerID else { return }
            watchlistOverride = !isSaved
            onSeerrWatchlistChange?(!isSaved)
            NotificationCenter.default.post(name: .seerrWatchlistDidChange, object: nil)
        } catch {
            if !Task.isCancelled { requestActionError = ErrorText.user(for: error) }
        }
    }

    private var backdropPath: String? {
        movieDetail?.backdropPath ?? tvDetail?.backdropPath ?? media.backdropPath
    }

    /// Same fetched-first order as `backdropPath`. Reading it off `media` alone left the hero blank for the whole visit when the screen was entered from My Requests, which navigates with a bare tmdb-id stub: the phone-portrait hero shows the poster ONLY, so the stub's nil poster was the entire hero.
    private var posterPath: String? {
        movieDetail?.posterPath ?? tvDetail?.posterPath ?? media.posterPath
    }

    private var visibleStatus: SeerrMediaStatus? {
        guard let status = mediaStatus, status != .unknown,
              !opensLibraryDetail || (status != .processing && status != .available) else { return nil }
        return status
    }

    private var mediaStatus: SeerrMediaStatus? {
        let info = movieDetail?.mediaInfo ?? tvDetail?.mediaInfo ?? media.mediaInfo
        let seerr = info?.displayStatus
        // Jellyfin ground truth: the whole title is gone, so override Seerr's stale "available" badge with .deleted.
        if (seerr == .available || seerr == .partiallyAvailable), titlePresence == .absent {
            return .deleted
        }
        return seerr
    }

    private var linkedLibraryID: String? {
        movieDetail?.mediaInfo?.jellyfinMediaId ?? tvDetail?.mediaInfo?.jellyfinMediaId ?? media.mediaInfo?.jellyfinMediaId
    }

    /// Seerr can supply the Jellyfin ID before its availability scan has caught up.
    private var hasLibraryMatch: Bool {
        let status = movieDetail?.mediaInfo?.status ?? tvDetail?.mediaInfo?.status ?? media.mediaInfo?.status
        return status == .available || status == .partiallyAvailable || linkedLibraryID?.isEmpty == false
    }

    #if os(tvOS)
    private var previewLibraryItem: JellyfinItem? {
        guard let catalogPreview, catalogPreview.matches(media, profile: appState.profileKey),
              let item = catalogPreview.libraryItem, catalogPreview.accepts(item, for: media) else { return nil }
        return item
    }
    #endif

    /// Only wait for a library route when there is evidence of a file, or when
    /// Catalog failed and Jellyfin is the only remaining way to open the title.
    private var shouldOpenLibraryDetail: Bool {
        guard opensLibraryDetail else { return false }
        #if os(tvOS)
        if previewLibraryItem != nil { return true }
        #endif
        #if os(iOS) || os(tvOS)
        return errorMessage != nil || hasLibraryMatch
        #else
        return true
        #endif
    }

    private var availableSeasons: [SeerrSeason]? {
        tvDetail?.seasons?.filter { $0.seasonNumber > 0 }
    }

    private var deviceRegion: String {
        Locale.current.region?.identifier ?? "US"
    }

    private var metadataRating: Double? {
        movieDetail?.voteAverage ?? tvDetail?.voteAverage ?? media.voteAverage
    }

    private var metadataRuntime: Int? {
        movieDetail?.runtime ?? tvDetail?.episodeRunTime?.first(where: { $0 > 0 })
    }

    private var runtimeLabel: String? { metadataRuntime.flatMap(durationLabel) }

    private func durationLabel(_ minutes: Int) -> String? {
        guard minutes > 0 else { return nil }
        return (TimeInterval(minutes) * 60).durationDisplay
    }

    private var movieReleases: TechFacts.MovieReleases {
        .init(releases: movieDetail?.releases, region: appState.seerrDiscoverRegion,
              fallbackPremiere: ReleaseDay(movieDetail?.releaseDate) ?? ReleaseDay(media.releaseDate))
    }

    private var detailFacts: TechFacts {
        let originalLanguage = movieDetail?.originalLanguage ?? tvDetail?.originalLanguage
        let local = libraryItem.map {
            TechFacts.resolve(item: $0, sourceID: nil, originalLanguageFallback: originalLanguage)
        }
        let info = detailInformation
        var sections: [TechFacts.Section] = []
        if !info.isEmpty {
            sections.append(TechFacts.Section(id: "about", title: "detail.title.information", rows: info))
        }
        if let local {
            sections += local.sections.filter { $0.id != "about" }
        } else if let languages = TechFacts.languages(originalLanguage: originalLanguage) {
            sections.append(languages)
        }
        return TechFacts(sections: sections, caption: local?.caption)
    }

    private var detailInformation: [TechFacts.Row] {
        let studios = movieDetail?.productionCompanies ?? tvDetail?.productionCompanies ?? []
        let networks = tvDetail?.networks ?? []
        let countries = movieDetail?.productionCountries ?? tvDetail?.productionCountries ?? []
        let releaseRows: [TechFacts.Row]
        if media.mediaType == .movie {
            releaseRows = movieReleases.rows
        } else {
            let premiere = [tvDetail?.firstAirDate, media.firstAirDate].lazy.compactMap(TechFacts.premiereText).first
            releaseRows = premiere.map { [TechFacts.Row(id: "premiere", label: .key("detail.tech.premiere"), value: $0)] } ?? []
        }
        let rows: [(String, LocalizedStringKey, String?)] = [
            ("certification", "detail.title.certification", metadataCertification),
            ("countries", "detail.title.originRegion", countries.compactMap(\.name).joined(separator: ", ")),
            ("studios", "detail.studios", (studios.isEmpty ? networks : studios).compactMap(\.name).joined(separator: ", ")),
            ("runtime", "detail.title.runtime", runtimeLabel)
        ]
        let facts = releaseRows + rows.compactMap { id, label, value -> TechFacts.Row? in
            guard let value, !value.isEmpty else { return nil }
            return TechFacts.Row(id: id, label: .key(label), value: value)
        } + TechFacts.MovieFinances(budget: movieDetail?.budget, revenue: movieDetail?.revenue).rows
        let localInfo = libraryItem.map { TechFacts.informationRows(for: $0) } ?? []
        let catalogIDs = Set(facts.map(\.id))
        return facts + localInfo.filter { !catalogIDs.contains($0.id) }
    }

    private var metadataCertification: String? {
        movieDetail?.certification(region: deviceRegion)
            ?? tvDetail?.certification(region: deviceRegion)
    }

    private var castMembers: [CastMember] {
        let cast = movieDetail?.credits?.cast ?? tvDetail?.credits?.cast ?? []
        return cast.prefix(15).map { member in
            let provider = PersonProviderIDs(tmdbID: member.id)
            let matches = castDirectory?.candidates(ids: provider, names: []) ?? []
            let aliases = PersonLibrary.aliases(of: nil, in: matches, catalogID: provider, names: [])
            let person = PersonLibrary.preferred(aliases)
            return CastMember(
                id: "\(member.id)",
                name: PersonName.display((person?.names ?? []) + aliases.flatMap(\.names) + [member.name]),
                role: member.character,
                imageURL: dependencies.seerrImageURLs.profile(
                    path: member.profilePath,
                    size: .covering(metrics.castImageWidth)
                ),
                personID: member.id,
                jellyfinPersonID: person?.id
            )
        }
    }

    /// Informational status for the season, or nil if untracked. Never gates requesting (status is display-only); a deleted/declined season must still be re-requestable.
    /// Layers Seerr's cached status with the Jellyfin ground-truth override: a stale "available" is downgraded to .deleted when the season's episode files are actually gone from the library.
    private func seasonStatus(_ season: SeerrSeason) -> SeerrMediaStatus? {
        seasonStatus(number: season.seasonNumber)
    }

    /// By number, because the request sheet asks that way: it holds season numbers, not the models.
    private func seasonStatus(number n: Int) -> SeerrMediaStatus? {
        let seerr = SeerrSeasonStatusResolver.status(seasonNumber: n, mediaInfo: tvDetail?.mediaInfo)
        // Jellyfin ground truth: override Seerr's stale available/partially-available with .deleted when the show is gone entirely (titlePresence absent) or this specific season has no episode files, so the user sees it's gone (and can re-request).
        if seerr == .available || seerr == .partiallyAvailable {
            if titlePresence == .absent { return .deleted }
            if let hasFiles = jellyfinSeasonHasFiles, hasFiles[n] != true {
                return .deleted
            }
        }
        return seerr
    }

    // MARK: - Actions

    private func load() async {
        #if os(tvOS)
        // A return from a collection or recommendation must keep the original
        // poster in the focus tree. A fresh loading screen would select Request.
        if !isLoading, errorMessage == nil, media.mediaType == .movie, movieDetail?.id == media.id {
            await refreshDetailAfterRequest()
            return
        }
        #endif
        let profile = appState.profileKey
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        if !opensLibraryDetail { loadCatalogExtras() }

        do {
            switch media.mediaType {
            case .movie:
                #if os(tvOS)
                if movieDetail == nil, let catalogPreview, catalogPreview.matches(media, profile: profile),
                   let movie = catalogPreview.movie {
                    movieDetail = movie
                    break
                }
                #endif
                movieDetail = try await dependencies.seerrMediaService.movieDetail(tmdbID: media.id)
            case .tv:
                #if os(tvOS)
                if tvDetail == nil, let catalogPreview, catalogPreview.matches(media, profile: profile),
                   let series = catalogPreview.series {
                    tvDetail = series
                    break
                }
                #endif
                tvDetail = try await dependencies.seerrMediaService.tvDetail(tmdbID: media.id)
            case .person, .unknown:
                return
            }
        } catch {
            errorMessage = ErrorText.user(for: error)
        }
        guard !Task.isCancelled, appState.profileKey == profile else { return }

        let resolveFirst = shouldOpenLibraryDetail
        if resolveFirst {
            await reconcileAvailability()
            guard !Task.isCancelled, appState.profileKey == profile, libraryItem == nil else { return }
        }
        if opensLibraryDetail { loadCatalogExtras() }

        if let first = availableSeasons?.map(\.seasonNumber).min() {
            viewedSeasonNumber = first
            Task { await loadSeasonEpisodes(seasonNumber: first) }
        }

        if !resolveFirst, errorMessage == nil {
            // Seerr can still be processing a file already on disk. Show the page now,
            // and enable Play in place if a bounded lookup confirms the file.
            isLoading = false
            await reconcileAvailability()
        }
    }

    private func loadCatalogExtras() {
        draft.options.setRequester(appState.activeSeerrUser)
        Task { await draft.options.load(service: dependencies.seerrServiceConfigService, mediaType: media.mediaType) }
        Task { await loadRecommendations() }
        Task { await loadRatings() }
    }

    /// Cross-checks Seerr's cached availability and resolves the library destination for a personal request.
    private func reconcileAvailability() async {
        guard let profile = appState.profileKey else { return }
        guard opensLibraryDetail || hasLibraryMatch else {
            libraryItem = nil
            return
        }

        let type: ItemType
        switch media.mediaType {
        case .movie: type = .movie
        case .tv: type = .series
        case .person, .unknown: return
        }

        do {
            let result = try await resolveLibraryItem(userID: profile.userID, type: type)
            guard !Task.isCancelled, appState.profileKey == profile else { return }
            let item: JellyfinItem
            switch result {
            case .found(let found): item = found.stamped(serverID: profile.serverID)
            case .gone:
                libraryItem = nil
                titlePresence = .absent
                return
            case .unresolved:
                libraryItem = nil
                titlePresence = .unknown
                return
            }

            if type == .movie {
                let hasFile = !item.isVirtual && item.mediaSources?.isEmpty == false
                libraryItem = hasFile ? item : nil
                titlePresence = hasFile ? .present : .absent
            } else {
                let seasons = try await dependencies.jellyfinItemService.getSeasons(seriesID: item.id, userID: profile.userID).items
                guard !Task.isCancelled, appState.profileKey == profile else { return }
                titlePresence = .present
                var hasFiles: [Int: Bool] = [:]
                for season in seasons {
                    guard let n = season.indexNumber else { continue }
                    hasFiles[n] = !season.isVirtual && (season.childCount ?? 0) > 0
                }
                jellyfinSeasonHasFiles = hasFiles
                libraryItem = hasFiles.values.contains(true) ? item : nil
            }
        } catch {
            guard !Task.isCancelled, appState.profileKey == profile else { return }
            titlePresence = .unknown
        }
    }

    private enum LibraryLookup {
        case found(JellyfinItem)
        /// Proven deleted.
        case gone
        /// Not found, which is not the same as gone.
        case unresolved
    }

    /// Jellyseerr's own `jellyfinMediaId` first: it is an exact link, written by the scan that decided this title is available. A 404 on it is real proof the item is gone, which no provider-id guess can give, but only for a user who could see it (`seesWholeLibrary`): a restricted profile gets the same 404 for an item outside its reach.
    /// A personal request can also find a replacement by provider ID after the old library link goes stale.
    private var titleShare: TitleDetailShare? {
        let kind: SharedTitleLink.Kind
        switch media.mediaType {
        case .movie: kind = .movie
        case .tv: kind = .series
        case .person, .unknown: return nil
        }
        return .title(.init(kind: kind, providers: .init(
            tmdb: media.id,
            imdb: tvDetail?.externalIds?.imdbId ?? movieDetail?.externalIds?.imdbId,
            tvdb: tvDetail?.externalIds?.tvdbId
        )))
    }

    private func resolveLibraryItem(userID: String, type: ItemType) async throws -> LibraryLookup {
        let service = dependencies.jellyfinItemService
        let seesWholeLibrary = appState.activeUser?.seesWholeLibrary == true
        var missing: LibraryLookup = .unresolved
        #if os(tvOS)
        if let item = previewLibraryItem, item.type == type {
            return .found(item)
        }
        #endif
        if let linkedID = linkedLibraryID, !linkedID.isEmpty {
            do {
                let linked = try await service.getItemDetail(userID: userID, itemID: linkedID)
                if linked.type == type { return .found(linked) }
            } catch let error as APIError where error.isNotFound {
                if seesWholeLibrary { missing = .gone }
            }
            if !opensLibraryDetail { return missing }
        }
        let title = (tvDetail?.name ?? movieDetail?.title ?? media.displayTitle)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // A nil search term fetches every item of this type. Reserve that fallback
        // for an actual library destination, never a speculative availability check.
        let allowLibraryScan = shouldOpenLibraryDetail
        guard !title.isEmpty || allowLibraryScan else { return missing }
        func find(searchTerm: String?) async throws -> JellyfinItem? {
            try await service.findByProviderIDs(
                userID: userID,
                tmdbID: media.id,
                tvdbID: tvDetail?.externalIds?.tvdbId,
                imdbID: tvDetail?.externalIds?.imdbId ?? movieDetail?.externalIds?.imdbId,
                includeItemTypes: [type],
                searchTerm: searchTerm
            )
        }
        var match = try await find(searchTerm: title.isEmpty ? nil : title)
        if allowLibraryScan, match == nil, !title.isEmpty {
            // A library entry can carry the same provider ID under a different localized title.
            try Task.checkCancellation()
            match = try await find(searchTerm: nil)
        }
        guard let match, match.type == type, match.tmdbID == nil || match.tmdbID == media.id else { return missing }
        if type == .movie {
            let detail = try await service.getItemDetail(userID: userID, itemID: match.id)
            guard detail.id == match.id, detail.type == type,
                  detail.tmdbID == nil || detail.tmdbID == media.id else { return .unresolved }
            return .found(detail)
        }
        return .found(match)
    }

    private func loadRecommendations() async {
        // Titles the server already has are dropped: this row is the catalog, and what is on the
        // server belongs on its own detail page, not behind a request button (Vincent, 2026-08-17).
        // A wall of owned recommendations, or a failing endpoint, falls through to similar.
        recommendations = await SeerrLibraryDedupe.suggestions(
            service: dependencies.seerrMediaService, mediaType: media.mediaType, tmdbID: media.id)
    }

    private func loadRatings() async {
        // Nothing to draw, nothing to ask for (upstream #127). IMDb counts as a community score.
        let prefs = dependencies.appearancePreferences
        let wantsIMDb = prefs.showCommunityRating && media.mediaType == .movie
        guard prefs.showCriticRating || wantsIMDb else { return }
        // Best-effort: the endpoint 404s when Seerr found neither score, leave the badges absent then.
        guard let ratings = try? await dependencies.seerrMediaService.ratings(
            mediaType: media.mediaType, tmdbID: media.id
        ) else { return }
        if let score = ratings.rt?.criticsScore { rtCriticsScore = score }
        if let score = ratings.imdb?.criticsScore { imdbRating = score }
    }

    /// Light refresh after a successful request: replaces only the mediaInfo-carrying detail (badges/chips pick up pending state); tab selection and episode lists stay untouched. NOT load(): that flips the full-screen loading state and re-runs config/recommendations.
    private func refreshDetailAfterRequest() async {
        do {
            switch media.mediaType {
            case .movie:
                movieDetail = try await dependencies.seerrMediaService.movieDetail(tmdbID: media.id)
            case .tv:
                tvDetail = try await dependencies.seerrMediaService.tvDetail(tmdbID: media.id)
            case .person, .unknown:
                break
            }
            // Re-reconcile so the Jellyfin presence verdict matches the refreshed mediaInfo; background so it doesn't extend the submit spinner, self-guards on Seerr still claiming availability.
            Task { await reconcileAvailability() }
        } catch {
            // Badges stay stale until the next open; not worth an alert.
        }
    }
}


private struct CatalogEpisodeList: View {
    let season: Int
    let episodes: [SeerrEpisode]
    let fallbackArtwork: URL?
    @Environment(\.dependencies) private var dependencies
    @State private var selected: SeerrEpisode?

    var body: some View {
        EpisodeListPage(title: String(localized: "detail.title.season \(season)")) {
            ForEach(episodes) { episode in
                let number = EpisodeMetadataFormatter.seasonEpisode(season: season, episode: episode.episodeNumber)
                let metadata = [number, TechFacts.premiereText(episode.airDate), episode.durationText]
                    .compactMap { $0 }.joined(separator: EpisodeMetadataFormatter.separator)
                BrowseMediaListRow(title: episode.name ?? episodeLabel(episode.episodeNumber),
                                   metadata: metadata, open: { selected = episode }) { size, focused in
                    AsyncCachedImage(url: dependencies.seerrImageURLs.episodeStill(path: episode.stillPath),
                                     fallbackURL: fallbackArtwork) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Color.Theme.surface.overlay(Image(systemName: "tv").foregroundStyle(.secondary))
                    }
                    .frame(width: size.width, height: size.height)
                    .clipShape(.rect(cornerRadius: ArtworkCorner.radius))
                    .overlay(MediaFocusRing(cornerRadius: ArtworkCorner.radius, isFocused: focused))
                } options: {
                    Button("detail.episode.showDetails", systemImage: "info.circle") { selected = episode }
                }
            }
        }
        .modifier(CatalogEpisodeInfo(selected: $selected, season: season))
    }
}

extension SeerrEpisode {
    var durationText: String? {
        guard let runtime, runtime > 0 else { return nil }
        return (TimeInterval(runtime) * 60).durationDisplay
    }
}

private struct CatalogEpisodeInfo: ViewModifier {
    @Binding var selected: SeerrEpisode?
    let season: Int

    func body(content: Content) -> some View {
        content.menuPresentation(item: $selected, panel: .plain) { episode in
            let seasonTitle = String(localized: "detail.title.season \(episode.seasonNumber ?? season)")
            DetailMoreOverlay(title: episode.name ?? episodeLabel(episode.episodeNumber),
                              synopsis: episode.overview,
                              summary: [seasonTitle, episodeLabel(episode.episodeNumber),
                                        TechFacts.premiereText(episode.airDate), episode.durationText].compactMap { $0 },
                              isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }))
        }
    }
}
