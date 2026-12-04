import SwiftUI

struct HomeView: View {
    #if os(iOS) || os(tvOS)
    var showsLibrary = false
    @State private var selectedLibraryKey: String?
    @State private var showsLibrarySettings = false
    #endif
    #if os(iOS)
    var profileControls: MobileTabProfileControls? = nil
    var onConnectSeerr: (() -> Void)? = nil
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @State private var selectedHomeSection: MobileHomeSection?
    @State private var selectedHomeGenre: JellyfinGenre?
    @State private var premiereFeed: PremiereFeed?

    private var profileOverlay: MobileTabProfileControls? {
        MobileTabProfileControls.usesToolbar ? nil : profileControls
    }

    private struct PremiereAccount: Equatable {
        let profile: ProfileKey
        let serverID: String
        let userID: Int
    }

    private struct PremiereFeed {
        let account: PremiereAccount
        let fetchedAt: Date
        let items: [MobileSearchPremiere]
    }
    #endif

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewModel: HomeViewModel?
    @State private var selectedItem: JellyfinItem?
    /// The hero's Play: the same detail page as a click on it, told to start playing once it is ready.
    @State private var heroPlayItem: JellyfinItem?
    /// A card menu's Play from Beginning rides the same route, told to start at zero.
    @State private var heroPlayFromBeginning = false
    @Environment(\.shellLeadingSlot) private var shellLeadingSlot
    @State private var selectedFilter: FilterDestination?
    /// Selection from a Seerr provider grid.
    @State private var selectedCatalogMedia: SeerrMedia?

    private func makeViewModel(userID: String) -> HomeViewModel {
        #if os(iOS)
        let surface: HomeViewModel.Surface = showsLibrary ? .mobileLibrary : .mobileHome
        #elseif os(tvOS)
        let surface: HomeViewModel.Surface = showsLibrary ? .mobileLibrary : .standard
        #else
        let surface: HomeViewModel.Surface = .standard
        #endif
        return HomeViewModel(
            libraryService: dependencies.jellyfinLibraryService,
            imageService: dependencies.jellyfinImageService,
            discoverService: dependencies.seerrDiscoverService,
            userID: userID,
            serverID: appState.activeServer?.id ?? userID,
            sources: dependencies.homeSources(activeUserID: userID),
            surface: surface
        )
    }

    /// Spinner accent: HomeView's NavigationStack resets the inherited TabView tint to white, so re-apply the effective tint to match the Live TV spinner.
    private var spinnerTint: Color {
        dependencies.appearancePreferences.effectiveTint
    }

    /// Which content row holds focus; nil when focus leaves the rows (Up from the top row to the tab bar). Drives auto-scroll-to-top so the tab bar isn't clipped on arrival from below.
    @FocusState private var focusedRowIndex: Int?

    /// Debounce for the focus-left-rows → scroll-to-top, cancelled/respawned on focus change; without it transient nils between row transitions trigger spurious scroll-to-top snaps.
    @State private var scrollResetTask: Task<Void, Never>?
    /// Set by a card's hold: the focus leaving the top row next is its context menu, not the tab bar.
    @State private var focusLeavesForMenu = false

    /// Same latch for requestContentReload, and for the same reason: without it every reappear would
    /// reload the whole feed on a signal that was already answered.
    @State private var lastHandledContentReload = 0

    /// Presents the single-field sheet that fills the server's empty URL slot (iOS only; tvOS has
    /// no URL editor).
    @State private var showAddURLSheet = false
    /// The running poster prefetch; each row that lands replaces it instead of stacking another (BRW-203).
    @State private var prefetchTask: Task<Void, Never>?

    /// The card whose show a menu asked to wipe; the alert below confirms before anything is sent.
    @State private var historyRemovalItem: JellyfinItem?
    /// Set when the server refused the removal: the viewer confirmed a destructive step, so a silent
    /// failure would read as done.
    @State private var historyRemovalError: String?

    /// True while something is presented over Home: a detail page or a filtered grid.
    private var isCovered: Bool {
        #if os(iOS)
        if selectedHomeSection != nil || selectedHomeGenre != nil || showsLibrarySettings { return true }
        #elseif os(tvOS)
        if showsLibrarySettings { return true }
        #endif
        return selectedItem != nil || selectedFilter != nil || selectedCatalogMedia != nil
    }

    @Environment(\.shellPageIsShown) private var pageIsShown

    /// Home is not the screen: covered, playing from a card, or (tvOS) another tab page on top.
    /// Every reload gate and the banner read this one value (audit BRW-201, BRW-R205).
    private var homeIsHidden: Bool {
        HomeVisibility.isHidden(covered: isCovered, heroPlayActive: heroPlayItem != nil, pageShown: pageIsShown,
                                playerPresented: playerCoverUp)
    }

    /// Any player modal over the app, whoever presented it (audit FR-BRW-1).
    @State private var playerCoverUp = PlayerModalPresence.isPlayerCoverUp

    private var homePage: some View {
        Group {
            if let vm = viewModel {
                if showsSelectedDownloads {
                    mainContent(vm: vm)
                } else if let state = blockingState(vm: vm) {
                    ServerUnreachableView(
                        state: state,
                        serverName: appState.activeServer?.name ?? "",
                        onAddExternalAddress: addExternalAddressAction(for: state),
                        onRetry: { await retry(vm: vm) },
                        onOpenDownloads: dependencies.downloadStore.items.isEmpty ? nil : { appState.requestedTab = .downloads }
                    )
                } else if showsLoading(vm: vm) {
                    loadingContent
                } else {
                    mainContent(vm: vm)
                }
            } else {
                loadingContent
            }
        }
        #if os(iOS)
        .mobileLoadingTransition(viewModel.map { showsLoading(vm: $0) } ?? true)
        #endif
        // Home runs full width under the sidebar rail and makes room for it here; the banner's
        // art reaches back under it (SidebarShell.fullBleedTabs). Starting at the screen edge
        // puts the page inside tvOS's 80 pt overscan margin, and the NavigationStack hands that
        // margin to this root view, which then sat 80 pt further in on top of the slot. Only
        // here does ignoring it take (measured in a harness: on the shell's side of the stack,
        // and as scroll content margins, it changed nothing).
        .padding(.leading, shellLeadingSlot)
        .ignoresSafeArea(.container, edges: shellLeadingSlot > 0 ? .leading : [])
        #if os(iOS)
        .overlay(alignment: .topTrailing) {
            if !showsLibrary, viewModel.map({ showsLoading(vm: $0) || blockingState(vm: $0) != nil }) ?? true {
                profileOverlay
            }
        }
        .toolbarVisibility((MobileTabProfileControls.usesToolbar && profileControls != nil)
                           || (isCovered && !showsLibrarySettings) || heroPlayItem != nil ? .visible : .hidden,
                           for: .navigationBar)
        .tabletProfileToolbar(profileControls)
        #elseif os(tvOS)
        .overlay(alignment: .topTrailing) {
            if !showsLibrary {
                TVProfileButton()
                    .padding(.top, 14)
                    .padding(.trailing, 24)
            }
        }
        #endif
        // The cards' Play (menu and remote button) takes the same autoplay route as the hero's.
        // Below the covers, so a detail page's own rows do not ask this host for a second one.
        .environment(\.playMediaItem, PlayMediaItemAction { item, fromBeginning in
            heroPlayFromBeginning = fromBeginning
            heroPlayItem = item
        })
    }

    private var homeNavigation: some View {
        ThemeNavigationStack {
            homePage
            // Full-screen cover (over the tab bar) instead of a push: the bar is never hidden/removed, so it is never re-templated gray on return (tvOS 26). See detailCover.
            .detailCover(item: $selectedItem) { item in
                DetailRouterView(item: item)
            }
            .detailCover(item: $selectedCatalogMedia) { media in
                #if os(iOS)
                CatalogDetailView(media: media, opensLibraryDetail: true)
                #else
                CatalogDetailView(media: media)
                #endif
            }
            .detailCover(item: $heroPlayItem) { item in
                DetailRouterView(item: item, autoPlay: true, autoPlayFromBeginning: heroPlayFromBeginning)
            }
            .environment(\.cardMenuWillOpen, CardMenuWillOpenAction { focusLeavesForMenu = true })
            .detailCover(item: $selectedFilter) { filter in
                FilteredGridView(
                    title: filter.title,
                    query: filter.query,
                    smartProviderID: filter.smartProviderID,
                    smartProviderRegion: filter.smartProviderRegion,
                    cacheScope: filter.cacheScope,
                    sortScope: filter.sortScope,
                    hidesAudioPlaylists: filter.hidesAudioPlaylists,
                    sources: filter.sources
                )
                // A My Media tile from a combined Home's secondary browses that server (Sodalite#85).
                .environment(\.serverSession, filter.serverID.map { dependencies.sessionRegistry.session(forServerID: $0) })
            }
            #if os(iOS)
            .detailCover(item: $selectedHomeGenre) {
                MobileSearchLibrarySection.genre($0).destination(profile: appState.profileKey)
            }
            .navigationDestination(item: $selectedHomeSection) { section in
                if let viewModel {
                    mobileHomePage(section, vm: viewModel)
                        .detailCoverPush(hidesTabBar: false)
                }
            }
            #elseif os(tvOS)
            .navigationDestination(isPresented: $showsLibrarySettings) { HomeCustomizeView(librariesOnly: true) }
            #endif
        }
        #if os(iOS)
        .sheet(isPresented: $showsLibrarySettings) {
            ThemeNavigationStack {
                HomeCustomizeView(librariesOnly: true)
                    .toolbar(.visible, for: .navigationBar)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("common.close", systemImage: "xmark") { showsLibrarySettings = false }
                                .labelStyle(.iconOnly)
                                .foregroundStyle(.primary)
                                .accessibilityIdentifier("library.settings.close")
                        }
                    }
                    .themedNavigationDestination()
            }
            .tint(.primary)
            .themedPresentationBackground()
            .presentationSizing(.page)
        }
        #endif
    }

    var body: some View {
        let lifecycle = homeNavigation
        #if os(iOS)
        .task(id: pageIsShown && scenePhase == .active ? premiereAccount : nil) {
            if pageIsShown, scenePhase == .active, let account = premiereAccount {
                await loadPremieres(account)
            }
        }
        #endif
        .onAppear {
            guard let userID = appState.activeUser?.id else { return }
            if viewModel == nil {
                viewModel = makeViewModel(userID: userID)
                attachCallbacks(to: viewModel)
                viewModel?.isHidden = homeIsHidden
                Task { await viewModel?.loadContent() }
            } else {
                // Pick up new server-side content on the way back to the tab; the view model owns
                // the age that is worth a refetch, because the foreground observer below asks it
                // the same question.
                Task { await viewModel?.refreshIfStale(trigger: .tab) }
            }
        }
        // The app coming back to the foreground, which is the return `onAppear` does not cover: a
        // background round trip fires scenePhase transitions and nothing else (measured on tvOS
        // 26.5 and iOS 26.5). Without this, an Apple TV that slept with Sodalite open showed the
        // shelf from before it slept until the app was force quit (Sodalite#117).
        //
        // Not while something is presented over Home. The screen the user is actually on owns the
        // moment, and a fan-out landing on the shared request limiter next to a player that is
        // rebuilding its pipeline is the class of burst that starves a stream (Sodalite#12). The
        // observer below picks it up when the cover goes.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await viewModel?.refreshIfStale(trigger: .foreground, covered: homeIsHidden) }
        }
        // Home becoming the screen again. A cover dismiss fires no `onAppear` either (measured,
        // iOS 26.5), so this is the other half of the same gate: what the user changed behind the
        // cover already arrives by notification, what passed in the meantime does not.
        // Also the way back to a kept tvOS tab page, where `onAppear` never fires again (BRW-204).
        .onChange(of: homeIsHidden) { _, hidden in
            viewModel?.isHidden = hidden
            guard !hidden else { return }
            Task { await viewModel?.refreshIfStale(trigger: .coverDismissed) }
        }
        .modifier(PlayerCoverTracker(isUp: $playerCoverUp))
        .onReceive(NotificationCenter.default.publisher(for: .homeConfigDidChange)) { _ in
            viewModel?.reloadConfig()
            if homeIsHidden {
                viewModel?.markDirty()
            } else {
                viewModel?.scheduleConfigReload()
            }
        }

        let mediaUpdates = lifecycle
        .onReceive(NotificationCenter.default.publisher(for: .homeFavoritesDidChange)) { _ in
            // While something covers Home (detail/player), mark it stale instead of reloading now:
            // a fan-out landing on the shared limiter next to a player rebuilding its pipeline is the
            // class of burst that starves a stream (Sodalite#12, Audit 2026-09-25 BROWSE-1). The
            // `homeIsHidden` observer above does the one reload once Home is the screen again.
            Task { @MainActor in
                if homeIsHidden {
                    viewModel?.markDirty()
                } else {
                    await viewModel?.loadContent()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .homePlayedDidChange)) { _ in
            Task { @MainActor in
                if homeIsHidden {
                    viewModel?.markDirty()
                } else {
                    await viewModel?.loadContent()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .playbackProgressDidChange)) { note in
            // Patch the tile progress in place from the payload (race-free). While covered, that
            // patch is all this gets: the reload for structural changes (reorder, finished
            // drop-out) waits for the cover to actually go, instead of running once per auto-advance
            // right next to the player opening the next stream (Sodalite#12, Audit 2026-09-25
            // BROWSE-1). Not covered, reload now and re-apply so a stale cached re-fetch can't
            // regress the bar (issue #24).
            let itemID = note.userInfo?[PlaybackProgressKey.itemID] as? String
            let ticks = note.userInfo?[PlaybackProgressKey.positionTicks] as? Int64
            let seriesID = note.userInfo?[PlaybackProgressKey.seriesID] as? String
            let serverID = note.userInfo?[PlaybackProgressKey.serverID] as? String
            Task { @MainActor in
                // Watching a dropped show again is the way back for it.
                if let seriesID, let vm = viewModel {
                    DroppedSeriesStore.restore("\(serverID ?? vm.serverID)|\(seriesID)", scope: vm.homeScope)
                }
                if let itemID, let ticks {
                    viewModel?.applyPlaybackPosition(itemID: itemID, ticks: ticks)
                }
                if homeIsHidden {
                    viewModel?.markDirty()
                    return
                }
                // Coalesced: the offline progress sync and a binge both post in bursts (BRW-207).
                viewModel?.scheduleReload(applying: itemID.flatMap { id in ticks.map { (id, $0) } })
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .libraryItemDidReplace)) { _ in
            // Continue Watching is holding the id the library just replaced; reload so the row points at
            // the new item instead of failing playback on the corpse. Posted with the player up, so
            // a reload waits for Home to be the screen again.
            Task { @MainActor in
                if homeIsHidden {
                    viewModel?.markDirty()
                } else {
                    await viewModel?.loadContent()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .homeItemDidDelete)) { _ in
            // Reload so the deleted item drops out immediately instead of lingering until the next stale refresh.
            Task { @MainActor in
                if homeIsHidden {
                    viewModel?.markDirty()
                } else {
                    await viewModel?.loadContent()
                }
            }
        }

        let profileUpdates = mediaUpdates
        .onChange(of: appState.activeUser?.id) { _, newValue in
            // Profile switch: tear down the old VM so .onAppear rebuilds it with the new userID (else it keeps loading the previous profile's permissions/watch state).
            guard let userID = newValue else {
                viewModel = nil
                return
            }
            #if os(tvOS)
            selectedLibraryKey = nil
            #endif
            viewModel = makeViewModel(userID: userID)
            attachCallbacks(to: viewModel)
            viewModel?.isHidden = homeIsHidden
            Task { await viewModel?.loadContent() }
        }
        // The participating servers changed (Combine servers switched, a server added or muted):
        // repaint from that set's cached feed, then fetch (Sodalite#85).
        .onChange(of: dependencies.sessionRegistry.participantsRevision) { _, _ in
            guard let userID = appState.activeUser?.id, let vm = viewModel else { return }
            let sources = dependencies.homeSources(activeUserID: userID)
            guard vm.acceptsSources(sources) else { return }
            Task { await vm.updateSources(sources) }
        }

        // No serverDidSwitch handler here: TabRootView is `.id(appState.activeServer?.id)`, so a
        // switch tears this whole view down and `.onAppear` above builds a fresh view model on the
        // destination identity, hydrated from its own cached feed (Audit 2026-09-25 BROWSE-3). A
        // handler here duplicated that first load and, on iOS where Settings stays a sheet over a
        // live Home, could fire against the outgoing view model before AppRouter's probe repointed
        // `activeServer`.
        // A cause outside Home has made its last failure obsolete (the Local Network permission came
        // back, Sodalite#92). Home is still showing the error it hit while that was off, and only a
        // reload can retire it.
        return profileUpdates.task(id: appState.requestContentReload) {
            let signal = appState.requestContentReload
            guard signal > 0, signal != lastHandledContentReload else { return }
            lastHandledContentReload = signal
            defer {
                if Task.isCancelled, lastHandledContentReload == signal {
                    lastHandledContentReload = 0
                }
            }
            await viewModel?.loadContent()
        }
        // Pre-warm row artwork as rows land so first focus doesn't pay round-trip + decode. Keyed on the cross-row item-id set so it re-fires whenever row membership changes.
        .onChange(of: viewModel?.rows.flatMap({ $0.items.map(\.id) })) { _, _ in
            if let vm = viewModel { prefetchHomePosters(vm) }
        }
        // The fix for an off-network server, offered where the failure is (Sodalite#122).
        .addExternalAddressSheet(isPresented: $showAddURLSheet)
        .alert(
            "home.removeShowHistory.confirm.title",
            isPresented: Binding(
                get: { historyRemovalItem != nil },
                set: { if !$0 { historyRemovalItem = nil } }
            ),
            presenting: historyRemovalItem
        ) { item in
            Button("home.removeShowHistory.confirm.action", role: .destructive) { removeSeriesHistory(of: item) }
            Button("common.cancel", role: .cancel) {}
        } message: { item in
            Text("home.removeShowHistory.confirm.message \(item.seriesName ?? item.name)")
        }
        .alert(
            "home.removeShowHistory.failed.title",
            isPresented: Binding(
                get: { historyRemovalError != nil },
                set: { if !$0 { historyRemovalError = nil } }
            ),
            presenting: historyRemovalError
        ) { _ in
            Button("common.ok", role: .cancel) {}
        } message: { message in
            Text(message)
        }
    }

    /// Unplayed on the series is the server's own cascade: every episode loses its played mark,
    /// play count, last-played date and resume position, which is all the history Jellyfin keeps.
    private func removeSeriesHistory(of item: JellyfinItem) {
        guard let seriesID = item.seriesId else { return }
        let session = dependencies.sessionRegistry.session(for: item)
        Task {
            do {
                try await session.itemService.setPlayed(userID: session.userID, itemID: seriesID, isPlayed: false)
                NotificationCenter.default.post(name: .homePlayedDidChange, object: nil)
                TopShelfRefresher.invalidate()
            } catch {
                historyRemovalError = ErrorText.user(for: error)
            }
        }
    }

    private func showsLoading(vm: HomeViewModel) -> Bool {
        vm.isLoading || (dependencies.isCheckingJellyfinRoute && vm.loadFailedEntirely
            && vm.rows.isEmpty && vm.tagRows.isEmpty)
    }

    /// What Home shows instead of content, or nil to keep loading or keep showing rows.
    ///
    /// A failed Home fetch can decide only once the shared route check has finished.
    private func blockingState(vm: HomeViewModel) -> ServerReachability? {
        // A feed painted from disk is not evidence that the server answered (Sodalite#117), so the
        // verdict still speaks over it. Otherwise a cached shelf would stand in front of the
        // sentence that explains why none of its posters can load.
        let hasContent = !vm.tagRows.isEmpty || (!vm.rows.isEmpty && !vm.isShowingCachedFeed)
        return appState.serverReachability.blockingState(
            hasContent: hasContent,
            loadFailedEntirely: vm.loadFailedEntirely && !dependencies.isCheckingJellyfinRoute
        )
    }

    /// The add-an-external-address action, where there is both a slot to fill and a sheet to fill
    /// it in.
    ///
    /// tvOS has no URL editor at all, so there it stays nil and the screen offers Retry alone: a
    /// button that leads nowhere is worse than no button. The sentence above it is true on both.
    private func addExternalAddressAction(for state: ServerReachability) -> (() -> Void)? {
        ServerUnreachableView.addExternalAddressAction(
            state: state,
            server: appState.activeServer,
            present: { showAddURLSheet = true }
        )
    }

    private func attachCallbacks(to vm: HomeViewModel?) {
        vm?.onUnauthorized = { [registry = dependencies.sessionRegistry] in registry.mute(serverID: $0) }
        vm?.nextAiringLookup = { @MainActor [appState, dependencies] tmdbID in
            guard appState.isSeerrConnected else { throw SeerrLookupUnavailable() }
            return try await dependencies.seerrMediaService.tvDetail(tmdbID: tmdbID).nextEpisodeToAir
        }
    }

    /// Retry re-probes before it re-fetches, else the reload would run against the same stale
    /// verdict and paint this screen straight back.
    ///
    /// Only the probe is awaited. It settles in seconds and it is what decides whether this screen
    /// stays; the fan-out behind it needs the full round of request timeouts to give up on a server
    /// that is still down, and a Retry button that spins for three minutes would be the very bug
    /// this screen exists to remove.
    private func retry(vm: HomeViewModel) async {
        await dependencies.retryAfterFailure()
        Task { await vm.loadContent() }
    }

    /// Sodalite#66. True for an item the veil would blur while the row is showing show-level art
    /// (Continue Watching on Backdrop or Thumb). Its chain then stays off the episode's own still,
    /// and the card shows the show art unblurred: a backdrop is marketing art, not a plot point.
    private func needsSpoilerSafeArtwork(
        _ item: JellyfinItem,
        cwImage: AppearancePreferences.ContinueWatchingImage
    ) -> Bool {
        guard cwImage != .still else { return false }
        return SpoilerReveal.isHidden(
            item, dependencies: dependencies, appState: appState, surface: .artwork
        )
    }

    /// Hand the head of each row's artwork to `ImageCache.prefetch` so first focus doesn't pay round-trip + decode. Only the head, and only up to half the cache: the whole page was several times the budget and evicted the cards on screen (Sodalite#212, see `HomePrefetchPlan`). Reuses `vm.imageURL` so prefetched URLs match exactly what the cards request.
    private func prefetchHomePosters(_ vm: HomeViewModel) {
        let rows: [[URL]] = vm.rows.map { row in
            let cwImage = row.type.usesBackdrop
                ? dependencies.appearancePreferences.continueWatchingImage
                : .still
            return row.items.prefix(HomePrefetchPlan.headPerRow).compactMap { item in
                let spoilerSafe = needsSpoilerSafeArtwork(item, cwImage: cwImage)
                return vm.imageURL(
                    for: item, rowType: row.type, cwImage: cwImage, spoilerSafe: spoilerSafe
                )
            }
        }
        let limit = ImageCache.prefetchLimit(costLimit: ImageCache.shared.costLimit)
        let urls = HomePrefetchPlan.urls(rows: rows, limit: limit)
        guard !urls.isEmpty else { return }
        let auth = ImageAuth.snapshot(dependencies.sessionRegistry)
        // The cancelled run releases its URL claims as it drains; waiting for it keeps the
        // replacement from skipping them (audit review R-BROWSE-1).
        let previous = prefetchTask
        previous?.cancel()
        prefetchTask = Task.detached(priority: .utility) {
            await previous?.value
            let warmed = await ImageCache.prefetch(urls, auth: auth)
            let evicted = ImageCache.shared.takeEvictionCount()
            if warmed > 0 || evicted > 0 {
                LogTap.shared.note(
                    "[ImageCache] home prefetch warmed \(warmed) of \(urls.count) (limit \(limit),"
                        + " budget \(ImageCache.shared.costLimit / 1_000_000) MB),"
                        + " resident \(ImageCache.shared.residentBytes / 1_000_000) MB,"
                        + " evicted \(evicted) since last"
                )
            }
        }
    }

    @ViewBuilder
    private var loadingContent: some View {
        #if os(iOS)
        MobileLoadingGrid(style: showsLibrary ? .poster : .landscape)
            .padding(.horizontal, LayoutMetrics.current(hSizeClass).rowInset)
            .padding(.top, profileOverlay == nil ? 14 : TabRootView.profileChromeHeight)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background { pageBackground.ignoresSafeArea() }
        #else
        ProgressView()
            .tint(spinnerTint)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        #endif
    }

    @ViewBuilder
    private func mainContent(vm: HomeViewModel) -> some View {
        #if os(iOS)
        if showsLibrary {
            mobileLibrary(vm: vm)
        } else {
            contentView(vm: vm)
        }
        #elseif os(tvOS)
        if showsLibrary {
            televisionLibrary(vm: vm)
                .reservesShellBar()
        } else {
            contentView(vm: vm)
        }
        #else
        contentView(vm: vm)
        #endif
    }

    #if os(tvOS)
    @ViewBuilder
    private func televisionLibrary(vm: HomeViewModel) -> some View {
        let appearance = dependencies.appearancePreferences
        let libraries = MyMediaLibraries.prioritizingMobilePins(vm.myMediaTiles, pins: appearance.pinnedLibraryTabs,
                                                              tabOrder: appearance.tabOrder)
        let library = libraries.first(where: { $0.originKey == selectedLibraryKey })
            ?? libraries.first(where: { $0.libraryType == .movies })
            ?? libraries.first(where: { !MyMediaLibraries.isAnime($0) })

        if let library {
            let filter = makeLibraryFilter(for: library)
            let selector = LibraryGridSelector(
                selectedID: library.originKey,
                libraries: libraries.map {
                    .init(id: $0.originKey, title: $0.name, serverName: vm.serverLabel(forLibrary: $0))
                },
                onSelect: { selectedLibraryKey = $0 },
                onEdit: { showsLibrarySettings = true }
            )
            FilteredGridView(
                title: filter.title,
                query: filter.query,
                cacheScope: filter.cacheScope,
                sortScope: filter.sortScope,
                hidesAudioPlaylists: filter.hidesAudioPlaylists,
                sources: filter.sources,
                isTabRoot: true,
                librarySelector: selector
            )
            .id(library.originKey)
            .id(filter.query.collapseBoxSetItems)
            .environment(\.serverSession, filter.serverID.map { dependencies.sessionRegistry.session(forServerID: $0) })
        } else {
            VStack(spacing: 24) {
                ContentUnavailableView("home.mobile.library.empty", systemImage: "rectangle.stack")
                GlassActionButton(title: "settings.mobile.library.customize", systemImage: "slider.horizontal.3") {
                    showsLibrarySettings = true
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    #endif

    private func contentView(vm: HomeViewModel) -> some View {
        #if os(iOS)
        GeometryReader { geometry in
            scrollingContent(vm: vm, safeTop: geometry.safeAreaInsets.top)
                .scrollEdgeEffectHidden(true, for: .top)
                .ignoresSafeArea(.container, edges: .top)
        }
        #else
        scrollingContent(vm: vm)
        #endif
    }

    private func hero(_ vm: HomeViewModel) -> some View {
        HomeHeroCarousel(
            items: vm.heroItems,
            backdropURL: vm.heroBackdropURL(for:),
            tallBackdropURL: vm.heroTallBackdropURL(for:),
            posterURL: vm.heroPosterURL(for:),
            onOpen: { selectedItem = $0 },
            onPlay: {
                heroPlayFromBeginning = false
                heroPlayItem = $0
            },
            isCovered: homeIsHidden
        )
    }

    private func scrollingContent(vm: HomeViewModel, safeTop: CGFloat = 0) -> some View {
        ScrollViewReader { proxy in
            let scroll = ScrollView(.vertical, showsIndicators: false) {
                if vm.surface != .mobileHome {
                    // Keep the scroll-to-top anchor out of the full-bleed carousel's layout.
                    Color.clear.frame(height: 0).id("top")
                }
                if vm.surface != .mobileLibrary {
                    #if os(iOS)
                    if vm.heroItems.isEmpty {
                        Color.clear
                            .frame(height: safeTop + (profileOverlay == nil ? 0 : TabRootView.profileChromeHeight))
                            .overlay(alignment: .topTrailing) { profileOverlay.padding(.top, safeTop) }
                    } else {
                        hero(vm)
                            .overlay(alignment: .topTrailing) { profileOverlay.padding(.top, safeTop) }
                    }
                    #else
                    hero(vm)
                    #endif
                }
                #if os(iOS)
                if vm.surface == .mobileHome {
                    mobileHomeSections(vm: vm)
                } else {
                    customizedSections(vm: vm)
                }
                #else
                customizedSections(vm: vm)
                #endif
            }
            .drivesShellBar()
            #if os(tvOS)
            // The banner's art reaches past the scroll view's left edge, under the sidebar rail. The
            // rows clip themselves, so nothing else spills.
            scroll.scrollClipDisabled()
            // tvOS only: the move it answers is the focus engine handing Up to the tab bar. On the Mac
            // the hero rebuilds its buttons on every page, focus left the first row each time, and
            // the page jumped back to the top while someone was scrolling it.
            .onChange(of: focusedRowIndex) { oldValue, newValue in
                // Scroll to top only on a real top-row → tab-bar arrival, gated two ways:
                // 1. oldValue == 0: the focus engine routes Up to the tab bar only from the top row; a row-N→nil (N>0) is a transient between LazyVStack row materializations, not a tab-bar arrival.
                // 2. 200ms debounce: even a legit row-0→tab-bar transition (and a down-scroll past row 0) passes through nil for a beat; 200ms outlasts those transients but still feels immediate.
                scrollResetTask?.cancel()
                // 3. A card's context menu takes focus off the row the same way; scrolling then
                //    slid the page down under the lifted card, which read as the card jumping up.
                if focusLeavesForMenu {
                    focusLeavesForMenu = false
                    if newValue == nil { return }
                }
                guard newValue == nil, oldValue == 0 else { return }
                scrollResetTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(200))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.25)) {
                        proxy.scrollTo("top", anchor: .top)
                    }
                }
            }
            #else
            scroll
            #endif
        }
    }

    private func customizedSections(vm: HomeViewModel) -> some View {
        let sections = vm.orderedSections()
        return LazyVStack(alignment: .leading, spacing: 40) {
            if !vm.unreachableServerNames.isEmpty {
                CombinedHomeNotice(serverNames: vm.unreachableServerNames)
            }
            ForEach(Array(sections.enumerated()), id: \.element.id) { idx, section in
                switch section {
                case .media(let row) where row.type == .upcoming:
                    UpcomingRow(
                        items: row.items,
                        imageURLProvider: { vm.imageURL(for: $0, rowType: row.type) },
                        onItemSelected: { item in
                            if item.type == .movie {
                                selectedItem = item
                                return
                            }
                            // The episode has no page of its own yet, so the card opens its show.
                            guard let seriesID = item.seriesId else { return }
                            var series = JellyfinItem(seriesStub: seriesID, name: item.seriesName ?? "")
                            series.serverID = item.serverID
                            selectedItem = series
                        },
                        itemLabel: { vm.serverLabel(forItem: $0, in: row) },
                        verbatimTitle: vm.customTitle(forRow: row.id)
                    )
                    .focused($focusedRowIndex, equals: idx)

                case .media(let row):
                    mediaRow(row, vm: vm)
                        .focused($focusedRowIndex, equals: idx)

                case .tags(let tagRow):
                    TagRow(
                        title: tagRow.type.localizedTitle,
                        verbatimTitle: vm.customTitle(forRow: tagRow.id),
                        tags: tagRow.tags,
                        onTagSelected: { tagData in
                            selectedFilter = makeGenreFilter(for: tagData.genre)
                        }
                    )
                    .focused($focusedRowIndex, equals: idx)

                case .discoverProviders:
                    // Hide zero-match tiles. nil count = not yet computed, so first-run shows everything until the background precompute fills the dict and empties fade out.
                    let visibleProviders = CatalogProviders.networks.filter { provider in
                        let count = vm.providerItemCounts[provider.id]
                        return count == nil || count! > 0
                    }
                    if !visibleProviders.isEmpty {
                        CatalogProviderRow(
                            titleKey: HomeRowType.discoverProviders.localizedTitle,
                            verbatimTitle: vm.customTitle(forRow: HomeRowType.discoverProviders.rawValue),
                            providers: visibleProviders,
                            onSelect: { provider in
                                selectedFilter = makeJellyfinFilter(for: provider)
                            },
                            backdropFor: { provider in
                                vm.providerBackdrops[provider.id]
                            }
                        )
                        .focused($focusedRowIndex, equals: idx)
                    }

                case .libraries(let libraries):
                    if vm.surface != .mobileLibrary {
                        LibraryRow(
                            titleKey: HomeRowType.myMedia.localizedTitle,
                            verbatimTitle: vm.customTitle(forRow: HomeRowType.myMedia.rawValue),
                            libraries: libraries,
                            label: { vm.serverLabel(forLibrary: $0) },
                            onSelect: { library in
                                selectedFilter = makeLibraryFilter(for: library)
                            }
                        )
                        .focused($focusedRowIndex, equals: idx)
                    }
                }
                #if os(tvOS)
                if idx == 1 { televisionPersonalRows(vm: vm) }
                #endif
            }
            #if os(tvOS)
            if sections.count < 2 { televisionPersonalRows(vm: vm) }
            #endif
        }
        .padding(.vertical, vm.surface == .mobileLibrary ? 16 : 40)
    }

    #if os(tvOS)
    @ViewBuilder
    private func televisionPersonalRows(vm: HomeViewModel) -> some View {
        if let recommendations = vm.recommendedMovies, !recommendations.isEmpty {
            HorizontalMediaRow(
                title: "home.mobile.recommended",
                items: recommendations,
                imageURLProvider: { vm.imageURL(for: $0, rowType: .recentlyAdded) },
                onItemSelected: { selectedItem = $0 },
                cardStyle: .poster,
                presentation: .artworkOnly,
                subtitle: "home.mobile.recommended.subtitle"
            )
        }
        if !vm.recentlyWatched.isEmpty {
            HorizontalMediaRow(
                title: "home.mobile.watched",
                items: vm.recentlyWatched,
                imageURLProvider: { vm.imageService.backdropURL(for: $0, maxWidth: ImageWidth.wideCard) },
                fallbackURLProvider: { vm.imageService.posterURL(for: $0) },
                onItemSelected: { selectedItem = $0 },
                cardStyle: .landscape,
                presentation: .artworkOnly,
                subtitle: "home.mobile.watched.subtitle"
            )
        }
    }
    #endif

    private func mediaRow(
        _ row: HomeRowData, vm: HomeViewModel, subtitle: LocalizedStringKey? = nil,
        mobileTitle: String? = nil,
        onOpenSection: (() -> Void)? = nil
    ) -> some View {
        let usesMobilePoster = vm.surface == .mobileHome && row.type != .continueWatching
        let cwImage = row.type.usesBackdrop && !usesMobilePoster
            ? dependencies.appearancePreferences.continueWatchingImage
            : .still
        let rowStyle = vm.surface == .mobileHome
            ? (usesMobilePoster ? MediaCardStyle.poster : row.type.cardStyle)
            : ArtworkShape.style(for: row.items, default: row.type.cardStyle)
        return HorizontalMediaRow(
            title: row.type.localizedTitle,
            verbatimTitle: (vm.surface == .mobileHome ? mobileTitle : vm.customTitle(forRow: row.id))
                ?? (row.isCollectionShelf
                ? [row.libraryName ?? "", vm.serverLabel(forRow: row)].compactMap { $0 }.joined(separator: " · ")
                : row.type == .libraryLatest
                ? String(
                    format: String(
                        localized: "home.libraryLatest.format",
                        defaultValue: "Latest in %@"
                    ),
                    [row.libraryName ?? "", vm.serverLabel(forRow: row)].compactMap { $0 }.joined(separator: " · ")
                )
                : nil),
            items: row.items,
            imageURLProvider: {
                if usesMobilePoster { return mobilePoster($0, vm: vm) }
                return vm.imageURL(
                    for: $0,
                    rowType: row.type,
                    cwImage: cwImage,
                    spoilerSafe: needsSpoilerSafeArtwork($0, cwImage: cwImage)
                )
            },
            fallbackURLProvider: cwImage == .thumb
                ? {
                    vm.fallbackImageURL(
                        for: $0,
                        cwImage: cwImage,
                        spoilerSafe: needsSpoilerSafeArtwork($0, cwImage: cwImage)
                    )
                }
                : nil,
            onItemSelected: { selectedItem = $0 },
            cardStyle: rowStyle,
            showsSeriesArtwork: usesMobilePoster || cwImage != .still,
            itemLabel: { vm.serverLabel(forItem: $0, in: row) },
            onShowAll: showAllFilter(for: row).map { filter in { selectedFilter = filter } },
            presentation: vm.surface == .mobileHome
                ? (usesMobilePoster && row.type != .recentlyAdded ? .artworkOnly : .artworkWithBadges)
                : .standard,
            subtitle: subtitle,
            onOpenSection: onOpenSection,
            showsResumeControls: vm.surface == .mobileHome && row.type == .continueWatching
        )
        .environment(\.dropSeries, row.type == .continueWatching || row.type == .nextUp
            ? DropSeriesAction { item in
                DroppedSeriesStore.drop(item, fallbackServerID: vm.serverID, scope: vm.homeScope)
                withAnimation(.easeInOut(duration: 0.25)) { vm.removeDroppedSeries() }
            }
            : nil)
        .environment(\.removeSeriesHistory, row.type == .continueWatching || row.type == .nextUp
            ? DropSeriesAction { historyRemovalItem = $0 }
            : nil)
    }

    private func mobilePoster(_ item: JellyfinItem, vm: HomeViewModel) -> URL? {
        if item.type == .episode {
            if let seriesID = item.seriesId, let tag = item.seriesPrimaryImageTag {
                return vm.imageService.imageURL(itemID: seriesID, serverID: item.serverID,
                                                tag: tag, maxWidth: ImageWidth.card)
            }
            return vm.imageService.parentBackdropURL(for: item, maxWidth: ImageWidth.card)
        }
        return vm.imageService.posterURL(for: item)
    }

    #if os(iOS)
    private func mobileHomeSections(vm: HomeViewModel) -> some View {
        let profile = ProfileKey(serverID: vm.serverID, userID: vm.userID)
        return LazyVStack(alignment: .leading, spacing: 26) {
            if !vm.unreachableServerNames.isEmpty {
                CombinedHomeNotice(serverNames: vm.unreachableServerNames)
            }
            ForEach(vm.mobileHomeOptions.filter(\.isEnabled)) { option in
                mobileHomeSection(option, vm: vm, profile: profile)
            }
        }
        .padding(.top, 23)
        .padding(.bottom, 64)
    }

    @ViewBuilder
    private func mobileHomeSection(_ option: MobileHomeLayout.Option, vm: HomeViewModel, profile: ProfileKey) -> some View {
        let section = option.section
        let open = { selectedHomeSection = section }
        switch section {
        case .requests:
            if !dependencies.appearancePreferences.isTabHidden(.catalog) {
                MobileHomeRequestsRow(
                    isShown: !homeIsHidden,
                    onOpenSection: open,
                    onSelect: { selectedCatalogMedia = $0 },
                    onConnectSeerr: onConnectSeerr
                )
            }
        case .assistant:
            let profileRef = ProfileRef(serverID: profile.serverID, userID: profile.userID)
            MobileHomeAssistant(
                isShown: !homeIsHidden,
                revision: vm.loadGeneration,
                loadSuggestions: { feedback in
                    try await dependencies.mobileMovieSuggestions(for: profile,
                                                                 jellyfinRecommendations: vm.recommendedMovies ?? [],
                                                                 feedback: feedback)
                },
                imageURL: { item in
                    if UIDevice.current.userInterfaceIdiom == .pad,
                       let backdrop = vm.imageService.backdropURL(for: item, maxWidth: ImageWidth.fullBleed) {
                        return backdrop
                    }
                    return vm.imageURL(for: item, rowType: .recentlyAdded)
                },
                onSelect: { item in
                    guard appState.profileKey == profile, dependencies.isActiveProfile(profileRef) else { return }
                    selectedItem = item
                }
            )
            .id(profile)
            .id(AssistantModelStore.shared.revision)
            .padding(.horizontal, LayoutMetrics.current(hSizeClass).rowInset)
        case .recommendedMovies:
            MobileHomeRecommendations(
                items: vm.recommendedMovies,
                isShown: !homeIsHidden,
                imageURL: { vm.imageURL(for: $0, rowType: .recentlyAdded) },
                onSelect: { selectedItem = $0 },
                onOpenSection: open
            )
        case .recentlyWatched:
            if vm.recentlyWatched.isEmpty {
                MobileHomeEmptyRow(
                    title: "home.mobile.watched", subtitle: MobileHomeSection.recentlyWatched.subtitle,
                    message: "home.mobile.watched.empty",
                    onOpenSection: open
                )
            } else {
                HorizontalMediaRow(
                    title: "home.mobile.watched",
                    items: vm.recentlyWatched,
                    imageURLProvider: historyBackdrop(for:),
                    fallbackURLProvider: historyPoster(for:),
                    onItemSelected: { selectedItem = $0 },
                    cardStyle: .landscape,
                    presentation: .artworkOnly,
                    subtitle: MobileHomeSection.recentlyWatched.subtitle,
                    onOpenSection: open
                )
            }
        case .row(.genres):
            let genres = mobileGenres(vm: vm)
            if genres.isEmpty {
                MobileHomeEmptyRow(title: section.title, subtitle: "search.mobile.genres.subtitle",
                                   message: vm.isLoading ? nil : "home.mobile.genres.empty", onOpenSection: open)
            } else {
                MobileSearchGenreShelf(genres: genres, profile: profile, onOpenSection: open,
                                       onSelect: { selectedHomeGenre = $0 })
            }
        case .row(.upcoming):
            let premieres = mobilePremieres
            if premieres.isEmpty {
                MobileHomeEmptyRow(title: section.title, subtitle: "search.mobile.soon.subtitle",
                                   message: premiereMessage, onOpenSection: open)
            } else {
                MobileSearchPremieresShelf(premieres: premieres, onOpenSection: open, onSelect: { selectedCatalogMedia = $0 })
            }
        case .row(.discoverProviders):
            CatalogProviderRow(
                titleKey: section.title, providers: CatalogProviders.networks, onSelect: openProvider,
                backdropFor: { vm.providerBackdrops[$0.id] }, usesPortraitArtwork: true,
                imageURLs: dependencies.seerrImageURLs, onOpenSection: open,
                artworkSize: LayoutMetrics.current(hSizeClass).posterSize
            )
        case .row, .libraryLatest:
            if let row = vm.rows.first(where: { $0.id == option.id }) {
                mediaRow(row, vm: vm, subtitle: section.subtitle, mobileTitle: option.libraryTitle, onOpenSection: open)
            } else {
                MobileHomeEmptyRow(title: section.title, subtitle: section.subtitle,
                                   message: vm.isLoading ? nil : mobileEmptyMessage(section),
                                   onOpenSection: open, verbatimTitle: option.libraryTitle)
            }
        }
    }

    private func mobileEmptyMessage(_ section: MobileHomeSection) -> LocalizedStringKey {
        switch section {
        case .row(.continueWatching): "home.mobile.continue.empty"
        case .row(.recentlyAdded): "home.mobile.added.empty"
        default: "home.mobile.section.empty"
        }
    }

    private func mobileGenres(vm: HomeViewModel) -> [JellyfinGenre] {
        vm.tagRows.first { $0.type == .genres }?.tags.map(\.genre)
            ?? FilterCache.shared.genreCatalog(identity: vm.cacheIdentity) ?? []
    }

    private var premiereAccount: PremiereAccount? {
        guard viewModel?.mobileHomeOptions.contains(where: { $0.section == .row(.upcoming) && $0.isEnabled }) == true,
              SeerrSurfacePolicy.browsingEnabled(appState: appState, appearance: dependencies.appearancePreferences),
              let profile = appState.profileKey, let server = appState.activeSeerrServer,
              let userID = dependencies.myRequestsSeerrUserID else { return nil }
        return PremiereAccount(profile: profile, serverID: server.id, userID: userID)
    }

    private var mobilePremieres: [MobileSearchPremiere] {
        guard let premiereFeed, premiereFeed.account == premiereAccount else { return [] }
        let today = Calendar.current.startOfDay(for: .now)
        return premiereFeed.items.filter { $0.date >= today }
    }

    private var premiereMessage: LocalizedStringKey? {
        if premiereAccount == nil {
            return dependencies.isRestoringSeerrForActiveProfile ? nil : "home.mobile.premieres.connect"
        }
        return premiereFeed?.account == premiereAccount ? "home.mobile.premieres.empty" : nil
    }

    private func loadPremieres(_ account: PremiereAccount) async {
        if let premiereFeed, premiereFeed.account == account, Date.now.timeIntervalSince(premiereFeed.fetchedAt) < 900 { return }
        let premieres = await MobileSearchPremiere.upcoming(using: dependencies.seerrDiscoverService) { premiereAccount == account }
        guard !Task.isCancelled, premiereAccount == account else { return }
        premiereFeed = PremiereFeed(account: account, fetchedAt: .now, items: premieres)
    }

    private func openProvider(_ provider: CatalogProvider) {
        selectedFilter = makeJellyfinFilter(for: provider)
    }

    private func historyBackdrop(for item: JellyfinItem) -> URL? {
        dependencies.jellyfinImageService.backdropURL(for: item, maxWidth: ImageWidth.wideCard)
    }

    private func historyPoster(for item: JellyfinItem) -> URL? {
        dependencies.jellyfinImageService.posterURL(for: item, maxWidth: ImageWidth.wideCard)
    }

    @ViewBuilder
    private func mobileHomePage(_ section: MobileHomeSection, vm: HomeViewModel) -> some View {
        switch section {
        case .row(.continueWatching):
            let image = dependencies.appearancePreferences.continueWatchingImage
            MobileHomeMediaPage(
                section: section,
                emptyMessage: "home.mobile.continue.empty",
                items: vm.rows.first(where: { $0.type == .continueWatching })?.items ?? [],
                cardStyle: .landscape,
                imageURL: {
                    vm.imageURL(for: $0, rowType: .continueWatching, cwImage: image,
                                spoilerSafe: needsSpoilerSafeArtwork($0, cwImage: image))
                },
                fallbackURL: {
                    vm.fallbackImageURL(for: $0, cwImage: image,
                                        spoilerSafe: needsSpoilerSafeArtwork($0, cwImage: image))
                },
                showsSeriesArtwork: image != .still,
                loadItems: { await expandedHomeRow(.continueWatching, vm: vm) }
            )
        case .requests:
            MobileHomeRequestsPage(onConnectSeerr: onConnectSeerr)
        case .row(.recentlyAdded):
            MobileHomeMediaPage(
                section: section,
                emptyMessage: "home.mobile.added.empty",
                items: vm.rows.first(where: { $0.type == .recentlyAdded })?.items ?? [],
                cardStyle: .poster,
                imageURL: { mobilePoster($0, vm: vm) },
                loadItems: { await expandedHomeRow(.recentlyAdded, vm: vm) }
            )
        case .recommendedMovies:
            MobileHomeMediaPage(
                section: section,
                emptyMessage: "home.mobile.recommended.empty",
                items: vm.recommendedMovies ?? [],
                cardStyle: .poster,
                imageURL: { vm.imageURL(for: $0, rowType: .recentlyAdded) },
                loadItems: { await vm.loadRecommendedMovies(limit: 30) }
            )
        case .recentlyWatched:
            MobileHomeMediaPage(
                section: section,
                emptyMessage: "home.mobile.watched.empty",
                items: vm.recentlyWatched,
                cardStyle: .landscape,
                imageURL: historyBackdrop(for:),
                fallbackURL: historyPoster(for:),
                loadItems: { await vm.loadRecentlyWatched(limit: 60) }
            )
        case .row(.genres):
            if let profile = appState.profileKey {
                MobileSearchGenresPage(genres: mobileGenres(vm: vm), profile: profile)
            }
        case .row(.upcoming):
            MobileSearchPremieresPage(premieres: mobilePremieres, emptyMessage: premiereMessage)
        case .row(.discoverProviders):
            MobileHomeArtworkGrid(title: Text(section.title), style: .poster) { size in
                ForEach(CatalogProviders.networks) { provider in
                    ProviderTile(title: provider.name, backdropURL: vm.providerBackdrops[provider.id],
                                 logoURL: dependencies.seerrImageURLs.duotoneLogo(path: provider.logoPath),
                                 usesPortraitArtwork: true, artworkSize: size) { openProvider(provider) }
                }
            }
        case .row, .libraryLatest:
            if let option = vm.mobileHomeOptions.first(where: { $0.section == section }), let config = option.fetchConfig(at: 0) {
                MobileHomeMediaPage(section: section, emptyMessage: mobileEmptyMessage(section),
                                    items: vm.rows.first { $0.id == option.id }?.items ?? [], cardStyle: .poster,
                                    imageURL: { mobilePoster($0, vm: vm) }, showsSeriesArtwork: true,
                                    loadItems: { await expandedHomeRow(config, vm: vm) }, verbatimTitle: option.libraryTitle)
            }
        case .assistant:
            EmptyView()
        }
    }

    private func expandedHomeRow(_ type: HomeRowType, vm: HomeViewModel) async -> [JellyfinItem]? {
        let config = HomeRowConfig(type: type, isEnabled: true, sortOrder: 0)
        return await expandedHomeRow(config, vm: vm)
    }

    private func expandedHomeRow(_ config: HomeRowConfig, vm: HomeViewModel) async -> [JellyfinItem]? {
        let limit = 60
        let rows = await vm.fetchAcrossSources(config, limit: limit)
        guard !rows.isEmpty, !Task.isCancelled else { return nil }
        let merged = HomeMerger.merge(
            rows.map(\.items), type: config.type,
            mergedContinueWatching: vm.mergesNextUp,
            limit: limit
        )
        return Array(merged.prefix(limit))
    }

    @ViewBuilder
    private func mobileLibrary(vm: HomeViewModel) -> some View {
        let appearance = dependencies.appearancePreferences
        let libraries = MyMediaLibraries.prioritizingMobilePins(vm.myMediaTiles, pins: appearance.pinnedLibraryTabs,
                                                              tabOrder: appearance.tabOrder)
        let library = libraries.first(where: { $0.originKey == selectedLibraryKey })
            ?? libraries.first(where: { $0.libraryType == .movies })
            ?? libraries.first(where: { !MyMediaLibraries.isAnime($0) })
        let downloadsID = LibraryGridSelector.downloadsID
        let showsDownloads = showsSelectedDownloads || (library == nil && !vm.isLoading)
        let selector = LibraryGridSelector(
            selectedID: showsDownloads ? downloadsID : library?.originKey ?? "",
            libraries: libraries.map {
                LibraryGridSelector.Entry(id: $0.originKey, title: $0.name, serverName: vm.serverLabel(forLibrary: $0))
            } + [
                LibraryGridSelector.Entry(id: downloadsID, title: String(localized: "library.mobile.downloads"), serverName: nil),
            ],
            onSelect: { selectedLibraryKey = $0 },
            onEdit: { showsLibrarySettings = true }
        )

        if showsDownloads {
            DownloadsView(librarySelector: selector)
        } else if let library {
            let filter = makeLibraryFilter(for: library)
            FilteredGridView(
                title: filter.title,
                query: filter.query,
                cacheScope: filter.cacheScope,
                sortScope: filter.sortScope,
                hidesAudioPlaylists: filter.hidesAudioPlaylists,
                sources: filter.sources,
                isTabRoot: true,
                librarySelector: selector
            )
            .id(selector.selectedID)
            .id(filter.query.collapseBoxSetItems)
            .environment(\.serverSession, filter.serverID.map { dependencies.sessionRegistry.session(forServerID: $0) })
        } else {
            loadingContent
        }
    }
    #endif

    private var showsSelectedDownloads: Bool {
        #if os(iOS)
        showsLibrary && selectedLibraryKey == LibraryGridSelector.downloadsID
        #else
        false
        #endif
    }

    /// Pairs a tile key with the session; nil before a user is resolved, which leaves the grid uncached rather than caching under a guess.
    private func cacheScope(_ key: String) -> FilterCacheScope? {
        appState.cacheIdentity.map { FilterCacheScope(key: key, identity: $0) }
    }

    /// A genre or provider tile's cache slot: the combined one when servers are combined, so the
    /// grid and the precompute that pre-warms it agree on one slot (Sodalite#85).
    private func homeTileScope(_ key: String) -> FilterCacheScope? {
        guard let vm = viewModel, vm.sources.count > 1 else { return cacheScope(key) }
        return FilterCacheScope(key: key, identity: vm.feedIdentity)
    }

    private var combinedSources: [HomeSource]? {
        guard let sources = viewModel?.sources, sources.count > 1 else { return nil }
        return sources
    }

    private func makeJellyfinFilter(for provider: CatalogProvider) -> FilterDestination {
        // A provider tile filters the LOCAL library by Studio (pipe-joined aliases catch "Disney+" and "Walt Disney Pictures"), augmented by the smart-provider TMDB watch-provider hint so studio-tag-less titles surface (Modern Family on Disney+, Bluey via Ludo Studio).
        let region = Locale.current.region?.identifier ?? "US"
        return FilterDestination(
            title: provider.name,
            query: ItemQuery(
                includeItemTypes: [.movie, .series],
                sortBy: "SortName",
                sortOrder: "Ascending",
                limit: 200,
                studioNames: provider.jellyfinStudioNames,
                // Card fields only, and the same set the provider precompute writes into this
                // tile's FilterCache entry: the grid and its pre-warmed cache must hold the same
                // shape of item, else a tap swaps one for the other (Sodalite#68).
                fields: JellyfinEndpoint.homeRowFields
            ),
            smartProviderID: provider.tmdbWatchProviderID,
            smartProviderRegion: region,
            cacheScope: homeTileScope(FilterCacheKey.Home.provider(id: provider.id, region: region)),
            sources: combinedSources
        )
    }

    /// The full list behind a capped "All Movies" / "All Series" row; nil while the row is not full,
    /// since it then already shows everything there is.
    private func showAllFilter(for row: HomeRowData) -> FilterDestination? {
        if row.isCollectionShelf { return collectionShelfFilter(for: row) }
        guard row.type == .allMovies || row.type == .allSeries,
              row.items.count >= HomeMerger.limit(for: row.type, mergedContinueWatching: false) else { return nil }
        return allItemsFilter(row.type == .allMovies ? .movie : .series)
    }

    /// Every movie or every series on every combined server, alphabetical. The grid behind both the
    /// rows' Show All and My Media's "All" tiles (Sodalite#240), so the two share one cache slot and
    /// one remembered sort.
    private func allItemsFilter(_ type: ItemType) -> FilterDestination {
        let rowType: HomeRowType = type == .movie ? .allMovies : .allSeries
        return FilterDestination(
            title: String(localized: type == .movie ? "home.allMovies" : "home.allSeries"),
            query: ItemQuery(
                includeItemTypes: [type],
                sortBy: "SortName",
                sortOrder: "Ascending",
                limit: 50,
                fields: JellyfinEndpoint.homeRowFields
            ),
            cacheScope: homeTileScope(FilterCacheKey.Home.row(rowType.rawValue)),
            sortScope: sortScopeID.map { LibrarySortScope.homeRow(rowType.rawValue, scope: $0) },
            sources: combinedSources
        )
    }

    /// A shelf that filled its fetch has more folders behind it: the whole library, in the same
    /// one-level, server-ordered shape the row asked for.
    private func collectionShelfFilter(for row: HomeRowData) -> FilterDestination? {
        guard let libraryID = row.libraryID,
              row.items.count >= HomeViewModel.collectionShelfQuery(libraryID: libraryID).limit ?? 0
        else { return nil }
        let library = JellyfinLibrary(
            id: libraryID, name: row.libraryName ?? "", collectionType: "boxsets", imageTags: nil, serverID: row.serverID
        )
        return FilterDestination(
            title: library.name,
            query: HomeViewModel.collectionShelfQuery(libraryID: libraryID, limit: 50),
            cacheScope: FilterCacheScope(
                key: FilterCacheKey.Home.row(row.id),
                identity: viewModel?.gridIdentity(forLibrary: library) ?? appState.cacheIdentity
                    ?? CacheIdentity(serverID: "", userID: "")
            ),
            serverID: viewModel?.sources.first(where: { $0.serverID == row.serverID && !$0.isActive })?.serverID
        )
    }

    private func makeGenreFilter(for genre: JellyfinGenre) -> FilterDestination {
        FilterDestination(
            title: genre.name,
            query: genre.browseQuery(limit: 50),
            cacheScope: homeTileScope(FilterCacheKey.Home.genre(name: genre.name)),
            sortScope: sortScopeID.map { LibrarySortScope.genre(name: genre.name, scope: $0) },
            sources: combinedSources
        )
    }

    private func makeLibraryFilter(for library: JellyfinLibrary) -> FilterDestination {
        if MyMediaLibraries.isAnime(library) { return makeGenreFilter(for: .anime()) }
        if let type = MyMediaLibraries.aggregateType(library) { return allItemsFilter(type) }
        let grouping = HomeRowConfig.collectionGrouping(scope: appState.profileKey?.storageScope ?? "")
        let query = MyMediaLibraries.gridQuery(
            for: library, grouping: grouping,
            scopesCollections: MyMediaLibraries.scopesCollections(library, among: viewModel?.myMediaLibraries ?? [])
        )
        return FilterDestination(
            title: library.name,
            query: query,
            cacheScope: FilterCacheScope(
                key: FilterCacheKey.Home.library(id: library.id, grouping: grouping),
                identity: viewModel?.gridIdentity(forLibrary: library) ?? appState.cacheIdentity
                    ?? CacheIdentity(serverID: "", userID: "")
            ),
            sortScope: sortScopeID.map { LibrarySortScope.library(id: library.id, scope: $0) },
            hidesAudioPlaylists: MyMediaLibraries.hidesAudioPlaylists(library.libraryType),
            serverID: viewModel?.sources.first(where: { $0.serverID == library.serverID && !$0.isActive })?.serverID
        )
    }

    /// Profile scope the sort choice is filed under; nil only before a session exists, which is also
    /// when no tile can be tapped.
    private var sortScopeID: String? {
        appState.profileKey?.storageScope
    }
}

struct FilterDestination: Identifiable, Hashable {
    let id = UUID()
    let title: String
    let query: ItemQuery
    /// TMDB watch-provider id augmenting the studio filter with Jellyseerr's live "streaming now" list, picking up studio-tag-less titles (Modern Family on Disney+, Suits on Netflix). nil runs only the studio match.
    var smartProviderID: Int?
    /// ISO 3166-1 alpha-2 region for smartProviderID; TMDB watch-provider data is region-specific (Disney+ DE != US), defaults to Locale.current.
    var smartProviderRegion: String?
    /// Where FilteredGridView caches this tile's results: the key, independent of smartProviderID so broadcast-only tiles (ABC/NBC/CBS) still cache and feed the empty-tile-hide pass, plus the session that fetched them. nil leaves the tile uncached.
    var cacheScope: FilterCacheScope?
    /// Where the grid's sort choice is stored (Sodalite#78); nil leaves the tile on Title A-Z without a control.
    var sortScope: LibrarySortScope?
    /// Playlists view only: drop the audio playlists the type filter cannot separate (see FilteredGridView).
    var hidesAudioPlaylists = false
    /// The secondary server a combined Home's library tile belongs to; nil browses the active one.
    var serverID: String? = nil
    /// A combined Home's servers for a genre or provider tile; the grid pages through all of them.
    var sources: [HomeSource]? = nil

    // Identity is the per-instance id; the sources carry services, which have no equality.
    static func == (lhs: FilterDestination, rhs: FilterDestination) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}


/// One quiet line above the shelf naming the servers that did not answer this round (Sodalite#85).
private struct CombinedHomeNotice: View {
    let serverNames: [String]

    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }

    var body: some View {
        Text(String(
            format: String(localized: "home.serverUnreachable.format", defaultValue: "%@ is not reachable right now"),
            serverNames.formatted(.list(type: .and))
        ))
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.leading, metrics.rowLeading(shellPaysLeading: shellPaysLeading))
        .padding(.trailing, metrics.rowInset)
    }
}

/// Keeps `HomeView.playerCoverUp` current from the player presence notification (audit FR-BRW-1).
private struct PlayerCoverTracker: ViewModifier {
    @Binding var isUp: Bool

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: .playerModalPresenceDidChange)) { _ in
            isUp = PlayerModalPresence.isPlayerCoverUp
            // The modal chain can still list the player in its didDisappear; look once more.
            if isUp {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(600))
                    isUp = PlayerModalPresence.isPlayerCoverUp
                }
            }
        }
    }
}
