import Combine
import SwiftUI

struct HomeView: View {
    #if os(iOS) || os(tvOS)
    var showsLibrary = false
    @State private var selectedLibraryKey: String?
    @State private var showsLibrarySettings = false
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @State private var selectedHomeSection: MobileHomeSection?
    @State private var selectedHomeGenre: JellyfinGenre?
    @State private var premiereFeed: PremiereFeed?
    @State private var homeRequests = MobileHomeRequests()

    private struct PremiereAccount: Equatable {
        let profile: ProfileKey
        let serverID: String
        let userID: Int
    }

    private struct PremiereFeed {
        let account: PremiereAccount
        let feed: MobileSearchPremiere.Feed
    }
    #else
    private var showsLibrary: Bool { false }
    #endif
    #if os(iOS)
    @State private var resumeLaunch: HomeResumeLaunch?
    var libraryDownloadsRequest: UUID?
    var profileControls: MobileTabProfileControls? = nil
    var onConnectSeerr: (() -> Void)? = nil

    private var profileOverlay: MobileTabProfileControls? {
        MobileTabProfileControls.usesToolbar ? nil : profileControls
    }

    #elseif os(tvOS)
    @State private var showsSeerrSettings = false
    @State private var selectedRecommendation: JellyfinItem?
    @State private var presentedHeroTrailer: TVHeroTrailerHandoff?
    @Environment(\.shellPageFocusRequest) private var shellPageFocusRequest
    @Environment(\.focusShellTab) private var focusShellTab

    private enum TelevisionDestination: Identifiable {
        case detail(JellyfinItem, trailer: TVHeroTrailerHandoff?)
        case catalog(SeerrMedia)
        case play(JellyfinItem, fromBeginning: Bool)
        case filter(FilterDestination)
        case genre(JellyfinGenre)
        case section(MobileHomeSection)
        case recommendation(JellyfinItem)

        var id: String {
            switch self {
            case .detail(let item, _): "detail-\(item.originKey)"
            case .catalog(let media): "catalog-\(media.stableKey)"
            case .play(let item, let fromBeginning): "play-\(item.originKey)-\(fromBeginning)"
            case .filter(let filter): "filter-\(filter.id)"
            case .genre(let genre): "genre-\(genre.id)"
            case .section(let section): "section-\(section.id)"
            case .recommendation(let item): "recommendation-\(item.originKey)"
            }
        }
    }

    private var televisionDestination: Binding<TelevisionDestination?> {
        Binding {
            if let selectedItem { return .detail(selectedItem, trailer: presentedHeroTrailer) }
            if let selectedCatalogMedia { return .catalog(selectedCatalogMedia) }
            if let heroPlayItem { return .play(heroPlayItem, fromBeginning: heroPlayFromBeginning) }
            if let selectedFilter { return .filter(selectedFilter) }
            if let selectedHomeGenre { return .genre(selectedHomeGenre) }
            if let selectedHomeSection { return .section(selectedHomeSection) }
            if let selectedRecommendation { return .recommendation(selectedRecommendation) }
            return nil
        } set: { destination in
            guard destination == nil else { return }
            presentedHeroTrailer?.returnToCarousel()
            presentedHeroTrailer = nil
            selectedItem = nil
            selectedCatalogMedia = nil
            heroPlayItem = nil
            selectedFilter = nil
            selectedHomeGenre = nil
            selectedHomeSection = nil
            selectedRecommendation = nil
        }
    }
    #endif

    #if os(iOS) || os(tvOS)
    private var visibleHomeProfile: ProfileKey? {
        guard !showsLibrary, !appState.isLoading, !homeIsHidden, scenePhase == .active else { return nil }
        return appState.profileKey
    }

    private var assistantPreparationProfile: ProfileKey? {
        guard viewModel?.mobileHomeOptions.contains(where: { $0.section == .assistant && $0.isEnabled }) == true else { return nil }
        return visibleHomeProfile
    }
    #endif

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewModel: HomeViewModel?
    @Namespace private var playbackCards
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var transferringNextUp = false

    private var playbackBinding: HomePlaybackBinding? {
        guard scenePhase == .active, !homeIsHidden, !appState.isLoading,
              let vm = viewModel, vm.serverID == appState.activeServer?.id,
              vm.userID == appState.activeUser?.id else { return nil }
        return HomePlaybackBinding(vm, dependencies: dependencies)
    }
    @State private var selectedItem: JellyfinItem?
    /// The hero's Play: the same detail page as a click on it, told to start playing once it is ready.
    @State private var heroPlayItem: JellyfinItem?
    @State private var heroMeasurement: PlayMeasurement?
    /// A card menu's Play from Beginning rides the same route, told to start at zero.
    @State private var heroPlayFromBeginning = false
    @Environment(\.shellLeadingSlot) private var shellLeadingSlot
    @State private var selectedFilter: FilterDestination?
    /// Selection from a Seerr provider grid.
    @State private var selectedCatalogMedia: SeerrMedia?
    #if os(macOS)
    @State private var showsWatchlist = false
    #endif

    private func makeViewModel(userID: String) -> HomeViewModel {
        #if os(iOS) || os(tvOS)
        let surface: HomeViewModel.Surface = showsLibrary ? .mobileLibrary : .mobileHome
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
    @State private var watchlistDismissalCount = 0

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
        #if os(iOS) || os(tvOS)
        if selectedHomeSection != nil || selectedHomeGenre != nil || showsLibrarySettings { return true }
        #endif
        #if os(tvOS)
        if showsSeerrSettings || selectedRecommendation != nil { return true }
        #endif
        #if os(macOS)
        if showsWatchlist { return true }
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

    @Environment(\.homeLaunchPreparation) private var homeLaunch

    private var launchFeed: HomeLaunchPreparation.Feed? {
        guard homeLaunch != nil, !showsLibrary, let vm = viewModel, !vm.loadFailedEntirely else { return nil }
        let hasHeroAnswer = vm.heroLoaded != nil || !vm.heroItems.isEmpty || vm.currentHeroSelection.mode == .off
        return .init(profile: ProfileKey(serverID: vm.serverID, userID: vm.userID),
                     rowsFinished: vm.lastLoadedAt != nil,
                     heroIDs: hasHeroAnswer ? vm.heroItems.map(\.originKey) : nil)
    }

    private var preparesArtwork: Bool {
        !homeIsHidden || (homeLaunch != nil && !showsLibrary && !isCovered && !playerCoverUp)
    }

    private var posterPrefetchIDs: [String]? {
        #if os(iOS) || os(tvOS)
        guard preparesArtwork else { return nil }
        #endif
        guard let vm = viewModel else { return nil }
        var keys = vm.rows.flatMap { $0.items.prefix(HomePrefetchPlan.headPerRow).map(\.originKey) }
        #if os(iOS) || os(tvOS)
        keys += vm.recentlyWatched.prefix(HomePrefetchPlan.headPerRow).map(\.originKey)
        keys += (vm.recommendedMovies ?? []).prefix(HomePrefetchPlan.headPerRow).map(\.originKey)
        #endif
        return keys
    }

    /// Any player modal over the app, whoever presented it (audit FR-BRW-1).
    @State private var playerCoverUp = PlayerModalPresence.isPlayerCoverUp

    @Environment(\.performanceRootAvailable) private var performanceRootAvailable

    private var launchResult: PerformanceReport.Outcome? {
        guard !showsLibrary, performanceRootAvailable, !homeIsHidden, scenePhase == .active,
              let vm = viewModel, vm.userID == appState.activeUser?.id else { return nil }
        if blockingState(vm: vm) != nil { return .failed }
        guard !showsLoading(vm: vm) else { return nil }
        if vm.loadFailedEntirely { return .failed }
        if !vm.heroItems.isEmpty || vm.rows.contains(where: { !$0.items.isEmpty })
            || vm.tagRows.contains(where: { !$0.tags.isEmpty }) { return .success }
        return vm.lastLoadedAt == nil ? nil : .empty
    }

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
        #if os(iOS) || os(tvOS)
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
        // Most cards use the hero's autoplay route. Resume cards already know the exact title.
        // Below the covers, so a detail page's own rows do not ask this host for a second one.
        .environment(\.playMediaItem, homePlayAction())
        #if os(iOS)
        .homeResumePlayer(resumeLaunch)
        #endif
    }

    private func homePlayAction(row: HomeRowType? = nil) -> PlayMediaItemAction {
        #if os(iOS)
        let source: PlayMediaItemAction.Source = row == .continueWatching ? .resumeRow : .page
        #else
        let source: PlayMediaItemAction.Source = .page
        #endif
        return PlayMediaItemAction(source: source) { item, fromBeginning in
            guard let vm = viewModel, let target = row?.isPlaybackRow == true ? vm.currentPlaybackItem(item) : item,
                  canOpen(target, in: vm) else { return }
            #if os(iOS)
            if source == .resumeRow, HomeResumeLaunch.canStart(target) {
                resumeLaunch = HomeResumeLaunch(target, fromBeginning: fromBeginning,
                                               appState: appState, dependencies: dependencies)
                return
            }
            #endif
            heroMeasurement = PlayMeasurement()
            heroPlayFromBeginning = fromBeginning
            heroPlayItem = target
        }
    }

    private func canOpen(_ item: JellyfinItem, in vm: HomeViewModel) -> Bool {
        guard vm.serverID == appState.activeServer?.id, vm.userID == appState.activeUser?.id,
              let session = dependencies.sessionRegistry.resolve(serverID: item.serverID) else { return false }
        return vm.sources.contains { $0.serverID == session.server?.id && $0.userID == session.userID }
    }

    private func playDestination(_ item: JellyfinItem, fromBeginning: Bool) -> some View {
        DetailRouterView(item: item, autoPlay: true, autoPlayFromBeginning: fromBeginning)
            .environment(\.pendingHomePlay, heroMeasurement)
            .onDisappear { [heroMeasurement] in heroMeasurement?.cancel() }
    }

    private var homeNavigation: some View {
        ThemeNavigationStack {
            homePage
            .environment(\.cardMenuWillOpen, CardMenuWillOpenAction { focusLeavesForMenu = true })
            #if os(tvOS)
            .detailCoverModal(item: televisionDestination, onDismiss: { watchlistDismissalCount += 1 }) { destination in
                switch destination {
                case .detail(let item, let trailer):
                    DetailRouterView(item: item)
                        .environment(\.tvHeroTrailerHandoff, trailer)
                case .catalog(let media):
                    CatalogDetailView(media: media, opensLibraryDetail: true)
                case .play(let item, let fromBeginning):
                    playDestination(item, fromBeginning: fromBeginning)
                case .filter(let filter):
                    HomeFilteredPage(filter: filter)
                case .genre(let genre):
                    MobileSearchLibrarySection.genre(genre).destination(profile: appState.profileKey)
                case .section(let section):
                    if let viewModel {
                        mobileHomePage(section, vm: viewModel)
                    }
                case .recommendation(let item):
                    if let vm = viewModel {
                        TVRecommendedMoviesPage(items: vm.recommendedMovies ?? [item], selected: item,
                                                canOpen: { canOpen($0, in: vm) }) {
                            await vm.loadRecommendedMovies(limit: 30, fields: TVRecommendedMoviesPage.fields)
                        }
                    }
                }
            }
            .navigationDestination(isPresented: $showsSeerrSettings) {
                SeerrSettingsView().themedNavigationDestination()
            }
            .navigationDestination(isPresented: $showsLibrarySettings) { HomeCustomizeView(librariesOnly: showsLibrary) }
            #else
            .detailCover(item: $selectedItem) { item in
                DetailRouterView(item: item)
            }
            .detailCover(item: $selectedCatalogMedia) { media in
                CatalogDetailView(media: media, opensLibraryDetail: true)
            }
            .detailCover(item: $heroPlayItem) { item in
                #if os(iOS)
                HomePlaybackDestination {
                    playDestination(item, fromBeginning: heroPlayFromBeginning)
                }
                #else
                playDestination(item, fromBeginning: heroPlayFromBeginning)
                #endif
            }
            .detailCover(item: $selectedFilter) { filter in
                HomeFilteredPage(filter: filter)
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
            #elseif os(macOS)
            .navigationDestination(isPresented: $showsWatchlist) {
                if let profile = appState.profileKey {
                    WatchlistView(profile: profile, customTitle: viewModel?.customTitle(forRow: HomeRowType.watchlist.rawValue))
                        .themedNavigationDestination()
                        .id(profile)
                }
            }
            #endif
            #endif
        }
        #if os(iOS)
        .id(libraryDownloadsRequest)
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
        let binding = playbackBinding
        let lifecycle = homeNavigation
        .task(id: binding, priority: .utility) {
            guard let binding, let vm = viewModel else { return }
            await vm.observePlayback(binding, dependencies: dependencies)
        }
        .onChange(of: launchResult, initial: true) { _, result in
            if let result { PerformanceIntervals.shared.finish(.coldHome, result) }
        }
        .onDisappear {
            if !showsLibrary { PerformanceIntervals.shared.finish(.coldHome, .cancelled) }
        }
        #if os(iOS)
        .onChange(of: libraryDownloadsRequest, initial: true) { _, request in
            guard showsLibrary, request != nil else { return }
            showsLibrarySettings = false
            selectedLibraryKey = LibraryGridSelector.downloadsID
        }
        #endif
        #if os(iOS) || os(tvOS)
        .task(id: visibleHomeProfile, priority: .utility) { [visibleHomeProfile] in
            guard let profile = visibleHomeProfile else { return }
            await dependencies.sessionRegistry.active.refreshReviewsAfterShowingHome(for: profile)
        }
        .task(id: assistantPreparationProfile, priority: .utility) { [assistantPreparationProfile] in
            guard !Task.isCancelled, let profile = assistantPreparationProfile else { return }
            await AsyncSemaphore.Lane.$requestContext.withValue(.background) {
                await dependencies.maintainMovieAssistant(for: profile)
            }
        }
        #endif
        #if os(iOS) || os(tvOS)
        .task(id: preparesArtwork && scenePhase == .active ? premiereAccount : nil) {
            if preparesArtwork, scenePhase == .active, let account = premiereAccount {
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
                Task { await viewModel?.refreshIfStale(trigger: .tab, covered: homeIsHidden) }
            }
        }
        // The app coming back to the foreground, which is the return `onAppear` does not cover: a
        // background round trip fires scenePhase transitions and nothing else (measured on tvOS
        // 26.5 and iOS 26.5). Without this, an Apple TV that slept with Mediaflow open showed the
        // shelf from before it slept until the app was force quit (upstream #117).
        //
        // Not while something is presented over Home. The screen the user is actually on owns the
        // moment, and a fan-out landing on the shared request limiter next to a player that is
        // rebuilding its pipeline is the class of burst that starves a stream (upstream #12). The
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
            guard let vm = viewModel else { return }
            if !homeIsHidden, !vm.mergesNextUp, HomeRowConfig.mergeContinueWatchingNextUp(scope: vm.homeScope) {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.52), completionCriteria: .removed) {
                    transferringNextUp = true
                    vm.reloadConfig()
                } completion: {
                    transferringNextUp = false
                }
            } else {
                vm.reloadConfig()
            }
            if homeIsHidden {
                vm.markDirty()
            } else {
                vm.scheduleConfigReload()
            }
        }

        let mediaUpdates = lifecycle
        .onReceive(NotificationCenter.default.publisher(for: .homeFavoritesDidChange)) { _ in
            // Library has no Home rows. Its grid handles this edit directly, and
            // reloading the library list would unmount it and lose its scroll position.
            guard !showsLibrary else { return }
            // While something covers Home (detail/player), mark it stale instead of reloading now:
            // a fan-out landing on the shared limiter next to a player rebuilding its pipeline is the
            // class of burst that starves a stream (upstream #12, Audit 2026-09-25 BROWSE-1). The
            // `homeIsHidden` observer above does the one reload once Home is the screen again.
            Task { @MainActor in
                if homeIsHidden {
                    viewModel?.markDirty()
                } else {
                    await viewModel?.loadContent()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .homePlayedDidChange).merge(
            with: NotificationCenter.default.publisher(for: .itemMetadataDidChange)
        )) { _ in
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
            // right next to the player opening the next stream (upstream #12, Audit 2026-09-25
            // BROWSE-1). Not covered, reload now and re-apply so a stale cached re-fetch can't
            // regress the bar (issue #24).
            let itemID = note.userInfo?[PlaybackProgressKey.itemID] as? String
            let ticks = note.userInfo?[PlaybackProgressKey.positionTicks] as? Int64
            let seriesID = note.userInfo?[PlaybackProgressKey.seriesID] as? String
            let serverID = note.userInfo?[PlaybackProgressKey.serverID] as? String
            let userID = note.userInfo?[PlaybackProgressKey.userID] as? String
            Task { @MainActor in
                guard let vm = viewModel, vm.sources.contains(where: {
                    $0.serverID == (serverID ?? vm.serverID) && (userID == nil || userID == $0.userID)
                }) else { return }
                // Watching a dropped show again is the way back for it.
                if let seriesID {
                    DroppedSeriesStore.restore("\(serverID ?? vm.serverID)|\(seriesID)", scope: vm.homeScope)
                }
                if let itemID, let ticks {
                    vm.applyPlaybackPosition(itemID: itemID, ticks: ticks, from: serverID)
                }
                if homeIsHidden {
                    viewModel?.markDirty()
                    return
                }
                // Coalesced: the offline progress sync and a binge both post in bursts (BRW-207).
                vm.scheduleReload(applying: itemID.flatMap { id in ticks.map { (id, $0) } }, from: serverID)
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
            selectedItem = nil
            selectedCatalogMedia = nil
            heroPlayItem = nil
            #if os(macOS)
            showsWatchlist = false
            #else
            if selectedHomeSection == .row(.watchlist) { selectedHomeSection = nil }
            #endif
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
        // repaint from that set's cached feed, then fetch (upstream #85).
        .onChange(of: dependencies.sessionRegistry.participantsRevision) { _, revision in
            guard let userID = appState.activeUser?.id, let vm = viewModel else { return }
            let sources = dependencies.homeSources(activeUserID: userID)
            guard vm.acceptsSources(sources) else { return }
            Task {
                guard revision == dependencies.sessionRegistry.participantsRevision, vm === viewModel else { return }
                await vm.updateSources(sources)
            }
        }

        // No serverDidSwitch handler here: TabRootView is `.id(appState.activeServer?.id)`, so a
        // switch tears this whole view down and `.onAppear` above builds a fresh view model on the
        // destination identity, hydrated from its own cached feed (Audit 2026-09-25 BROWSE-3). A
        // handler here duplicated that first load and, on iOS where Settings stays a sheet over a
        // live Home, could fire against the outgoing view model before AppRouter's probe repointed
        // `activeServer`.
        // A cause outside Home has made its last failure obsolete (the Local Network permission came
        // back, upstream #92). Home is still showing the error it hit while that was off, and only a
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
        .onChange(of: launchFeed, initial: true) { _, feed in
            if !showsLibrary { homeLaunch?.feed = feed }
        }
        // A change beyond the prefetch window needs no cancellation or rescheduling.
        .onChange(of: posterPrefetchIDs) { _, ids in
            guard let vm = viewModel, ids != nil else {
                prefetchTask?.cancel()
                return
            }
            prefetchHomePosters(vm)
        }
        // The fix for an off-network server, offered where the failure is (upstream #122).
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
        // A feed painted from disk is not evidence that the server answered (upstream #117), so the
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

    /// upstream #66. True for an item the veil would blur while the row is showing show-level art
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

    /// Hand the head of each row's artwork to `ImageCache.prefetch` so first focus doesn't pay round-trip + decode. Only the head, and only up to half the cache: the whole page was several times the budget and evicted the cards on screen (upstream #212, see `HomePrefetchPlan`). Reuses `vm.imageURL` so prefetched URLs match exactly what the cards request.
    private func prefetchHomePosters(_ vm: HomeViewModel) {
        var rows: [[URL]] = vm.rows.map { row in
            let cwImage = row.type.usesBackdrop
                ? dependencies.appearancePreferences.continueWatchingImage
                : .still
            return row.items.prefix(HomePrefetchPlan.headPerRow).compactMap { item in
                if vm.surface == .mobileHome && row.type != .continueWatching {
                    return shelfPoster(item, vm: vm)
                }
                let spoilerSafe = needsSpoilerSafeArtwork(item, cwImage: cwImage)
                return vm.imageURL(
                    for: item, rowType: row.type, cwImage: cwImage, spoilerSafe: spoilerSafe
                )
            }
        }
        #if os(iOS) || os(tvOS)
        if vm.surface == .mobileHome {
            rows.append(vm.recentlyWatched.prefix(HomePrefetchPlan.headPerRow).compactMap(historyBackdrop(for:)))
            rows.append((vm.recommendedMovies ?? []).prefix(HomePrefetchPlan.headPerRow).compactMap {
                vm.imageURL(for: $0, rowType: .recentlyAdded)
            })
        }
        #endif
        let limit = ImageCache.prefetchLimit(costLimit: ImageCache.shared.costLimit)
        let urls = HomePrefetchPlan.urls(rows: rows, limit: limit)
        let previous = prefetchTask
        previous?.cancel()
        let launch = showsLibrary ? nil : homeLaunch
        launch?.warmingPosters = !urls.isEmpty
        guard !urls.isEmpty else { return }
        let auth = ImageAuth.snapshot(dependencies.sessionRegistry)
        // The cancelled run releases its URL claims as it drains; waiting for it keeps the
        // replacement from skipping them (audit review R-BROWSE-1).
        prefetchTask = Task.detached(priority: .utility) {
            await previous?.value
            guard !Task.isCancelled else { return }
            let head = launch == nil ? 0 : min(urls.count, HomePrefetchPlan.headPerRow)
            var warmed = 0
            if let launch {
                warmed = await ImageCache.prefetch(Array(urls.prefix(head)), auth: auth)
                await MainActor.run {
                    if !Task.isCancelled { launch.warmingPosters = false }
                }
            }
            guard !Task.isCancelled else { return }
            warmed += await ImageCache.prefetch(Array(urls.dropFirst(head)), auth: auth)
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
        if showsLibrary {
            FilteredGridView.libraryPlaceholder
                .background { pageBackground.ignoresSafeArea() }
        } else {
            MobileLoadingGrid(style: .landscape)
                .padding(.horizontal, LayoutMetrics.current(hSizeClass).rowInset)
                .padding(.top, profileOverlay == nil ? 14 : TabRootView.profileChromeHeight)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background { pageBackground.ignoresSafeArea() }
        }
        #elseif os(tvOS)
        if showsLibrary {
            ProgressView()
                .tint(spinnerTint)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            MobileLoadingGrid(style: .landscape, spacing: LayoutMetrics.tv.itemSpacing)
                .padding(.horizontal, LayoutMetrics.tv.rowInset)
                .padding(.top, 86)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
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
            scrollingContent(vm: vm, safeTop: geometry.safeAreaInsets.top, mobileViewport: geometry.size)
                .scrollEdgeEffectHidden(true, for: .top)
                .ignoresSafeArea(.container, edges: .top)
        }
        #elseif os(tvOS)
        GeometryReader { geometry in
            scrollingContent(vm: vm, televisionViewportHeight: geometry.size.height
                + geometry.safeAreaInsets.top + geometry.safeAreaInsets.bottom)
        }
        #else
        scrollingContent(vm: vm)
        #endif
    }

    private func hero(_ vm: HomeViewModel, mobileViewport: CGSize = .zero,
                      televisionViewportHeight: CGFloat? = nil) -> some View {
        #if os(tvOS)
        let awaitsInitialTitles = vm.heroItems.isEmpty && vm.heroLoaded == nil && vm.currentHeroSelection.mode != .off
        let canTakeOpeningFocus = focusedRowIndex.map { $0 == 0 } ?? true
        let open: HomeHeroCarousel.OpenAction = { item, trailer in
            presentedHeroTrailer = trailer
            selectedItem = item
        }
        #else
        let awaitsInitialTitles = false
        let canTakeOpeningFocus = false
        let open: HomeHeroCarousel.OpenAction = { selectedItem = $0 }
        #endif
        return HomeHeroCarousel(
            items: vm.heroItems,
            backdropURL: vm.heroBackdropURL(for:),
            tallBackdropURL: vm.heroTallBackdropURL(for:),
            posterURL: vm.heroPosterURL(for:),
            onOpen: open,
            onPlay: {
                heroMeasurement = PlayMeasurement()
                heroPlayFromBeginning = false
                heroPlayItem = $0
            },
            isCovered: homeIsHidden,
            awaitsInitialTitles: awaitsInitialTitles,
            canTakeOpeningFocus: canTakeOpeningFocus,
            mobileViewport: mobileViewport,
            televisionViewportHeight: televisionViewportHeight
        )
    }

    private func scrollingContent(vm: HomeViewModel, safeTop: CGFloat = 0, mobileViewport: CGSize = .zero,
                                  televisionViewportHeight: CGFloat? = nil) -> some View {
        ScrollViewReader { proxy in
            let scroll = ScrollView(.vertical, showsIndicators: false) {
                #if os(tvOS)
                Color.clear.frame(height: 0).id("top")
                #endif
                if vm.surface != .mobileLibrary {
                    #if os(iOS)
                    if vm.heroItems.isEmpty {
                        Color.clear
                            .frame(height: safeTop + (profileOverlay == nil ? 0 : TabRootView.profileChromeHeight))
                            .overlay(alignment: .topTrailing) { profileOverlay.padding(.top, safeTop) }
                    } else {
                        hero(vm, mobileViewport: mobileViewport)
                            .overlay(alignment: .topTrailing) { profileOverlay.padding(.top, safeTop) }
                    }
                    #else
                    hero(vm, televisionViewportHeight: televisionViewportHeight)
                    #endif
                }
                #if os(iOS) || os(tvOS)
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
                guard newValue == nil, oldValue == 0, !homeIsHidden else { return }
                scrollResetTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(200))
                    guard !Task.isCancelled, !homeIsHidden else { return }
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
        let sections = vm.orderedSections().filter { section in
            if case .watchlist = section { return hasWatchlistShelf(vm) }
            return true
        }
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
                    mediaRow(row, vm: vm, canMerge: HomeRowConfig.canMergeNextUp(in: sections, at: idx))
                        .focused($focusedRowIndex, equals: idx)

                case .watchlist:
                    watchlistShelf(vm, customTitle: vm.customTitle(forRow: section.id))
                        .focused($focusedRowIndex, equals: idx)

                case .tags(let tagRow):
                    TagRow(
                        title: tagRow.type.localizedTitle,
                        verbatimTitle: vm.customTitle(forRow: tagRow.id),
                        subtitle: tagRow.type.subtitle,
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
                            },
                            subtitle: HomeRowType.discoverProviders.subtitle
                        )
                        .focused($focusedRowIndex, equals: idx)
                    }

                case .libraries(let libraries):
                    if vm.surface != .mobileLibrary {
                        LibraryRow(
                            titleKey: HomeRowType.myMedia.localizedTitle,
                            verbatimTitle: vm.customTitle(forRow: HomeRowType.myMedia.rawValue),
                            subtitle: HomeRowType.myMedia.subtitle,
                            libraries: libraries,
                            label: { vm.serverLabel(forLibrary: $0) },
                            onSelect: { library in
                                selectedFilter = makeLibraryFilter(for: library)
                            }
                        )
                        .focused($focusedRowIndex, equals: idx)
                    }
                }
            }
        }
        .padding(.vertical, vm.surface == .mobileLibrary ? 16 : 40)
    }

    private func hasWatchlistShelf(_ vm: HomeViewModel) -> Bool {
        let profile = ProfileKey(serverID: vm.serverID, userID: vm.userID)
        guard appState.profileKey == profile else { return false }
        // Keep the existing load-error notice if the saved list could not be read.
        return (try? dependencies.watchlistStore.state(for: profile).hasSavedTitles) ?? true
    }

    @ViewBuilder
    private func watchlistShelf(_ vm: HomeViewModel, customTitle: String? = nil) -> some View {
        let profile = ProfileKey(serverID: vm.serverID, userID: vm.userID)
        #if os(tvOS)
        let dismissalCount = watchlistDismissalCount
        #else
        let dismissalCount = 0
        #endif
        if appState.profileKey == profile {
            WatchlistView(profile: profile, customTitle: customTitle, onOpenSection: {
                #if os(macOS)
                showsWatchlist = true
                #else
                selectedHomeSection = .row(.watchlist)
                #endif
            }, onSelect: openWatchlistDestination, shelfDismissalCount: dismissalCount)
            .id(profile)
        }
    }

    private func openWatchlistDestination(_ destination: WatchlistDestination) {
        switch destination {
        case .library(let item): selectedItem = item
        case .catalog(let media): selectedCatalogMedia = media
        }
    }

    private func episodeTransfer(for row: HomeRowData, vm: HomeViewModel) -> HorizontalMediaRow.EpisodeTransfer? {
        if row.type == .nextUp {
            return .init(namespace: playbackCards, origins: Set(row.items.map(\.originKey)))
        }
        guard row.type == .continueWatching, vm.mergesNextUp else { return nil }
        let origins = Set(row.nextUpItems.map(\.originKey))
        return .init(namespace: playbackCards, origins: origins,
                     target: transferringNextUp ? row.nextUpItems.first?.originKey : nil)
    }

    private func mediaRow(
        _ row: HomeRowData, vm: HomeViewModel,
        canMerge: Bool = false,
        mobileTitle: String? = nil,
        onOpenSection: (() -> Void)? = nil
    ) -> some View {
        let usesArtworkShelf = vm.surface == .mobileHome
        let showsShelfPoster = usesArtworkShelf && row.type != .continueWatching
        let cwImage = row.type.usesBackdrop && !showsShelfPoster
            ? dependencies.appearancePreferences.continueWatchingImage
            : .still
        let rowStyle = usesArtworkShelf
            ? (showsShelfPoster ? MediaCardStyle.poster : row.type.cardStyle)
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
                if showsShelfPoster { return shelfPoster($0, vm: vm) }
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
            onItemSelected: { item in
                // Go to Show passes the parent series, which is not a resume tile.
                if row.type.isPlaybackRow && item.type != .series {
                    guard let current = vm.currentPlaybackItem(item), canOpen(current, in: vm) else { return }
                    selectedItem = current
                } else {
                    selectedItem = item
                }
            },
            cardStyle: rowStyle,
            showsSeriesArtwork: showsShelfPoster || cwImage != .still,
            itemLabel: { vm.serverLabel(forItem: $0, in: row) },
            onShowAll: showAllFilter(for: row).map { filter in { selectedFilter = filter } },
            presentation: usesArtworkShelf
                ? (showsShelfPoster && row.type != .recentlyAdded ? .artworkOnly : .artworkWithBadges)
                : .standard,
            subtitle: vm.surface == .mobileLibrary ? nil : row.type.subtitle,
            onOpenSection: onOpenSection,
            onMergeNextUp: canMerge && !vm.mergesNextUp ? {
                guard vm.homeScope == appState.profileKey?.storageScope else { return }
                HomeRowConfig.setMergeContinueWatchingNextUp(true, scope: vm.homeScope)
                NotificationCenter.default.post(name: .homeConfigDidChange, object: nil)
            } : nil,
            episodeTransfer: episodeTransfer(for: row, vm: vm),
            showsResumeControls: usesArtworkShelf && row.type == .continueWatching,
            keepsPlaybackFocus: row.type.isPlaybackRow,
            showsContentLogos: row.type == .continueWatching
        )
        .environment(\.playMediaItem, homePlayAction(row: row.type))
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

    private func shelfPoster(_ item: JellyfinItem, vm: HomeViewModel) -> URL? {
        if item.type == .episode {
            if let seriesID = item.seriesId, let tag = item.seriesPrimaryImageTag {
                return vm.imageService.imageURL(itemID: seriesID, serverID: item.serverID,
                                                tag: tag, maxWidth: ImageWidth.card)
            }
            return vm.imageService.parentBackdropURL(for: item, maxWidth: ImageWidth.card)
        }
        return vm.imageService.posterURL(for: item)
    }

    #if os(iOS) || os(tvOS)
    private func mobileHomeSections(vm: HomeViewModel) -> some View {
        let profile = ProfileKey(serverID: vm.serverID, userID: vm.userID)
        let appearance = dependencies.appearancePreferences
        let requestsEnabled = !appearance.isTabHidden(.catalog)
            && vm.mobileHomeOptions.contains { $0.isEnabled && $0.section == .requests }
        let account = requestsEnabled && SeerrSurfacePolicy.browsingEnabled(appState: appState, appearance: appearance)
            ? dependencies.watchlistRequestAccount : nil
        let refresh = MobileHomeRequests.Refresh(account: account, revision: homeRequests.revision,
                                                 active: preparesArtwork && scenePhase == .active)
        let requests = requestsEnabled ? homeRequests.content(
            for: account, restoring: dependencies.isRestoringSeerrForActiveProfile, connected: appState.isSeerrConnected
        ) : nil
        let sections = vm.visibleMobileHomeOptions(
            hasWatchlist: hasWatchlistShelf(vm), hasRequests: requests != nil,
            hasPremieres: mobilePremieres?.preview.isEmpty == false
        )
        let hasContent = !sections.isEmpty || !vm.unreachableServerNames.isEmpty
        #if os(tvOS)
        let spacing: CGFloat = 38
        let emptyHome = sections.isEmpty && vm.heroItems.isEmpty && vm.heroLoaded != nil
            && vm.lastLoadedAt != nil && !homeRequests.waitingForResults(for: account)
            && (premiereAccount == nil || mobilePremieres != nil)
        #else
        let spacing: CGFloat = 26
        #endif
        return LazyVStack(alignment: .leading, spacing: spacing) {
            if !vm.unreachableServerNames.isEmpty {
                CombinedHomeNotice(serverNames: vm.unreachableServerNames)
            }
            #if os(tvOS)
            if emptyHome {
                // A TV profile may turn off the carousel as well as every shelf.
                // Give Down a real destination, including for an empty library.
                ContentUnavailableView {
                    Label("home.mobile.section.empty", systemImage: "film.stack")
                } actions: {
                    GlassActionButton(title: "settings.home.customize", systemImage: "slider.horizontal.3") {
                        showsLibrarySettings = true
                    }
                    .focused($focusedRowIndex, equals: 0)
                    .onFocusMoveUp(focusShellTab)
                    .accessibilityIdentifier("home.empty.customize")
                }
                .containerRelativeFrame(.vertical) { height, _ in height * 0.8 }
            }
            #endif
            ForEach(Array(sections.enumerated()), id: \.element.id) { index, option in
                mobileHomeSection(option, vm: vm, profile: profile, requests: requests,
                                  canMerge: HomeRowConfig.canMergeNextUp(in: sections, at: index))
                    #if os(tvOS)
                    .focused($focusedRowIndex, equals: index)
                    #endif
            }
        }
        .task(id: refresh) { await homeRequests.load(refresh, using: dependencies) }
        .onReceive(NotificationCenter.default.publisher(for: .seerrRequestsDidChange)) { _ in
            homeRequests.revision &+= 1
        }
        #if os(tvOS)
        .padding(.top, hasContent ? 28 : 0)
        .onChange(of: shellPageFocusRequest) { _, _ in
            // The carousel handles this move when present. An empty or disabled
            // carousel must still provide a way down from the selected tab.
            guard vm.heroItems.isEmpty, emptyHome || !sections.isEmpty, !homeIsHidden else { return }
            focusedRowIndex = 0
        }
        #else
        .padding(.top, hasContent ? 23 : 0)
        #endif
        .padding(.bottom, hasContent ? 64 : 0)
    }

    @ViewBuilder
    private func mobileHomeSection(_ option: MobileHomeLayout.Option, vm: HomeViewModel, profile: ProfileKey,
                                   requests: MobileHomeRequests.Content?, canMerge: Bool) -> some View {
        let section = option.section
        let open = { selectedHomeSection = section }
        switch section {
        case .row(.watchlist):
            watchlistShelf(vm)
        case .requests:
            if let requests {
                MobileHomeRequestsRow(
                    content: requests,
                    onOpenSection: open,
                    onSelect: { selectedCatalogMedia = $0 },
                    onConnectSeerr: connectSeerrAction
                )
            }
        case .assistant:
            let profileRef = ProfileRef(serverID: profile.serverID, userID: profile.userID)
            let load: MobileAssistantSearch.Loader = { [dependencies] feedback, shown, request, execution, metrics in
                try await dependencies.mobileMovieSuggestions(for: profile,
                                                               jellyfinRecommendations: vm.recommendedMovies ?? [],
                                                               feedback: feedback, alreadyShown: shown,
                                                               viewingRequest: request, execution: execution, metrics: metrics)
            }
            let select: (JellyfinItem) -> Void = { item in
                guard appState.profileKey == profile, dependencies.isActiveProfile(profileRef) else { return }
                selectedItem = item
            }
            #if os(iOS)
            MobileHomeAssistant(
                isShown: !homeIsHidden,
                profile: profile,
                search: dependencies.mobileAssistantSearch,
                loadSuggestions: load,
                imageURL: { item in
                    if UIDevice.current.userInterfaceIdiom == .pad,
                       let backdrop = vm.imageService.backdropURL(for: item, maxWidth: ImageWidth.fullBleed) {
                        return backdrop
                    }
                    return vm.imageURL(for: item, rowType: .recentlyAdded)
                },
                onSelect: select
            )
            .id(profile)
            .padding(.horizontal, LayoutMetrics.current(hSizeClass).rowInset)
            #else
            TVHomeAssistantSection(isShown: !homeIsHidden, profile: profile, search: dependencies.mobileAssistantSearch,
                                   loadSuggestions: load, imageURL: {
                                       vm.imageService.backdropURL(for: $0) ?? vm.imageURL(for: $0, rowType: .recentlyAdded)
                                   },
                                   onSelect: select)
            .id(profile)
            #endif
        case .recommendedMovies:
            #if os(tvOS)
            let select: (JellyfinItem) -> Void = { selectedRecommendation = $0 }
            #else
            let select: (JellyfinItem) -> Void = { selectedItem = $0 }
            #endif
            MobileHomeRecommendations(
                items: vm.recommendedMovies ?? [],
                isShown: !homeIsHidden,
                imageURL: { vm.imageURL(for: $0, rowType: .recentlyAdded) },
                onSelect: select,
                onOpenSection: open
            )
        case .recentlyWatched:
            HorizontalMediaRow(
                title: "home.mobile.watched",
                items: vm.recentlyWatched,
                imageURLProvider: historyBackdrop(for:),
                fallbackURLProvider: historyPoster(for:),
                onItemSelected: { selectedItem = $0 },
                cardStyle: .landscape,
                presentation: .artworkOnly,
                subtitle: MobileHomeSection.recentlyWatched.subtitle,
                onOpenSection: open,
                showsContentLogos: true
            )
        case .row(.genres):
            MobileSearchGenreShelf(genres: vm.mobileGenres, profile: profile, onOpenSection: open,
                                   onSelect: { selectedHomeGenre = $0 })
        case .row(.upcoming):
            if let feed = mobilePremieres {
                MobileSearchPremieresShelf(premieres: feed.preview, columnCount: premiereColumns,
                                           onOpenSection: open) { premiere in
                    switch premiere.source {
                    case .movie(let media): selectedCatalogMedia = media
                    case .episode(_, let series): selectedItem = series
                    }
                }
            }
        case .row(.discoverProviders):
            CatalogProviderRow(
                titleKey: section.title, providers: CatalogProviders.networks, onSelect: openProvider,
                backdropFor: { vm.providerBackdrops[$0.id] }, subtitle: section.subtitle, usesPortraitArtwork: true,
                imageURLs: dependencies.seerrImageURLs, onOpenSection: open,
                artworkSize: LayoutMetrics.current(hSizeClass).posterSize
            )
        case .row, .libraryLatest:
            if let row = vm.rows.first(where: { $0.id == option.id }) {
                mediaRow(row, vm: vm, canMerge: canMerge, mobileTitle: option.libraryTitle, onOpenSection: open)
            }
        }
    }

    private var connectSeerrAction: (() -> Void)? {
        #if os(iOS)
        onConnectSeerr
        #else
        { showsSeerrSettings = true }
        #endif
    }

    private func mobileEmptyMessage(_ section: MobileHomeSection) -> LocalizedStringKey {
        switch section {
        case .row(.continueWatching): "home.mobile.continue.empty"
        case .row(.recentlyAdded): "home.mobile.added.empty"
        default: "home.mobile.section.empty"
        }
    }

    private var premiereAccount: PremiereAccount? {
        guard viewModel?.mobileHomeOptions.contains(where: { $0.section == .row(.upcoming) && $0.isEnabled }) == true,
              SeerrSurfacePolicy.browsingEnabled(appState: appState, appearance: dependencies.appearancePreferences),
              let profile = appState.profileKey, let server = appState.activeSeerrServer,
              let userID = dependencies.myRequestsSeerrUserID else { return nil }
        return PremiereAccount(profile: profile, serverID: server.id, userID: userID)
    }

    private var mobilePremieres: MobileSearchPremiere.Feed? {
        guard let premiereFeed, premiereFeed.account == premiereAccount else { return nil }
        return premiereFeed.feed
    }

    private var premiereColumns: Int {
        #if os(tvOS)
        2
        #else
        1
        #endif
    }

    private var premiereMessage: LocalizedStringKey? {
        if premiereAccount == nil {
            return dependencies.isRestoringSeerrForActiveProfile ? nil : "home.mobile.premieres.connect"
        }
        return premiereFeed?.account == premiereAccount ? "home.mobile.premieres.empty" : nil
    }

    private func loadPremieres(_ account: PremiereAccount) async {
        if let feed = mobilePremieres, Calendar.current.isDateInToday(feed.fetchedAt),
           Date.now.timeIntervalSince(feed.fetchedAt) < 900 { return }
        let premieres = await MobileSearchPremiere.upcoming(using: dependencies, profile: account.profile) {
            premiereAccount == account
        }
        guard !Task.isCancelled, premiereAccount == account else { return }
        premiereFeed = PremiereFeed(account: account, feed: premieres)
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
        case .row(.watchlist):
            if let profile = appState.profileKey {
                WatchlistView(profile: profile).id(profile)
            }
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
            #if os(iOS)
            MobileHomeRequestsPage(onConnectSeerr: onConnectSeerr)
            #else
            MobileHomeRequestsPage(onConnectSeerr: nil)
            #endif
        case .row(.recentlyAdded):
            MobileHomeMediaPage(
                section: section,
                emptyMessage: "home.mobile.added.empty",
                items: vm.rows.first(where: { $0.type == .recentlyAdded })?.items ?? [],
                cardStyle: .poster,
                imageURL: { vm.imageURL(for: $0, rowType: .recentlyAdded) },
                loadItems: { await expandedHomeRow(.recentlyAdded, vm: vm) }
            )
        case .recommendedMovies:
            #if os(tvOS)
            MobileHomeMediaPage(
                section: section, emptyMessage: "home.mobile.recommended.empty",
                items: vm.recommendedMovies ?? [], cardStyle: .poster,
                imageURL: { vm.imageURL(for: $0, rowType: .recentlyAdded) },
                loadItems: { await vm.loadRecommendedMovies(limit: 30, fields: TVRecommendedMoviesPage.fields) },
                recommendationAccess: { canOpen($0, in: vm) }
            )
            #else
            MobileHomeMediaPage(
                section: section,
                emptyMessage: "home.mobile.recommended.empty",
                items: vm.recommendedMovies ?? [],
                cardStyle: .poster,
                imageURL: { vm.imageURL(for: $0, rowType: .recentlyAdded) },
                loadItems: { await vm.loadRecommendedMovies(limit: 30) }
            )
            #endif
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
                MobileSearchGenresPage(genres: vm.mobileGenres, profile: profile)
            }
        case .row(.upcoming):
            MobileSearchPremieresPage(currentFeed: { mobilePremieres }, emptyMessage: premiereMessage,
                                      columnCount: premiereColumns)
        case .row(.discoverProviders):
            HomeProvidersPage(backdrops: vm.providerBackdrops, makeFilter: makeJellyfinFilter(for:))
        case .row, .libraryLatest:
            if let option = vm.mobileHomeOptions.first(where: { $0.section == section }), let config = option.fetchConfig(at: 0) {
                MobileHomeMediaPage(section: section, emptyMessage: mobileEmptyMessage(section),
                                    items: vm.rows.first { $0.id == option.id }?.items ?? [], cardStyle: .poster,
                                    imageURL: { shelfPoster($0, vm: vm) }, showsSeriesArtwork: true,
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
        if config.type == .continueWatching, vm.mergesNextUp {
            return HomeMerger.combinedPlayback(rows, limit: limit).items
        }
        let merged = HomeMerger.merge(
            rows.map(\.items), type: config.type,
            mergedContinueWatching: vm.mergesNextUp,
            limit: limit
        )
        return Array(merged.prefix(limit))
    }

    #endif

    #if os(iOS)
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
        let entries = LibraryGridSelector.mobileEntries(libraries, serverLabel: vm.serverLabel(forLibrary:))
        let selector = LibraryGridSelector(
            selectedID: showsDownloads ? downloadsID : library?.originKey ?? "",
            libraries: entries,
            onSelect: { key in
                if key == downloadsID, !showsDownloads { PerformanceIntervals.shared.begin(.downloads) }
                if key != downloadsID { PerformanceIntervals.shared.finish(.downloads, .cancelled) }
                selectedLibraryKey = key
            },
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
    /// grid and the precompute that pre-warms it agree on one slot (upstream #85).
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
                // shape of item, else a tap swaps one for the other (upstream #68).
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
    /// rows' Show All and My Media's "All" tiles (upstream #240), so the two share one cache slot and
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
        if MyMediaLibraries.isFavorites(library) {
            let key = HomeRowType.favorites.rawValue
            return FilterDestination(
                title: library.name, query: MyMediaLibraries.favoritesQuery(limit: 50),
                cacheScope: homeTileScope(FilterCacheKey.Home.row(key)),
                sortScope: sortScopeID.map { LibrarySortScope.homeRow(key, scope: $0) },
                sources: combinedSources
            )
        }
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
    /// Where the grid's sort choice is stored (upstream #78); nil leaves the tile on Title A-Z without a control.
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

private struct HomeFilteredPage: View {
    let filter: FilterDestination
    @Environment(\.dependencies) private var dependencies

    var body: some View {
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
        .environment(\.serverSession, filter.serverID.map { dependencies.sessionRegistry.session(forServerID: $0) })
    }
}

#if os(iOS) || os(tvOS)
private struct HomeProvidersPage: View {
    let backdrops: [Int: URL]
    let makeFilter: (CatalogProvider) -> FilterDestination
    @Environment(\.dependencies) private var dependencies
    @State private var selection: FilterDestination?

    var body: some View {
        MobileHomeArtworkGrid(title: Text(MobileHomeSection.row(.discoverProviders).title), style: .poster) { size in
            ForEach(CatalogProviders.networks) { provider in
                ProviderTile(title: provider.name, backdropURL: backdrops[provider.id],
                             logoURL: dependencies.seerrImageURLs.duotoneLogo(path: provider.logoPath),
                             usesPortraitArtwork: true, artworkSize: size) { selection = makeFilter(provider) }
            }
        }
        .detailCover(item: $selection) { HomeFilteredPage(filter: $0) }
    }
}
#endif


/// One quiet line above the shelf naming the servers that did not answer this round (upstream #85).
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

/// Home, Shortcuts and the widgets already identify a movie or episode. Keep the launcher
/// on the originating page, independent of lazy rows and detail navigation.
@MainActor @Observable
final class HomeResumeLaunch {
    let item: JellyfinItem
    let fromBeginning: Bool
    let profile: ProfileKey
    let source: ProfileKey
    let session: ServerSession
    let measurement: PlayMeasurement
    let isCurrent: () -> Bool
    var pending = true

    static func canStart(_ item: JellyfinItem) -> Bool {
        (item.type == .movie || item.type == .episode) && !item.isVirtual
    }

    init?(_ item: JellyfinItem, fromBeginning: Bool, appState: AppState, dependencies: DependencyContainer,
          authorized: @escaping () -> Bool = { true }) {
        guard Self.canStart(item), let profile = appState.profileKey,
              let session = dependencies.sessionRegistry.resolve(serverID: item.serverID),
              let serverID = session.server?.id, let userID = session.detailUserID(appState: appState) else { return nil }
        self.item = item
        self.fromBeginning = fromBeginning
        self.profile = profile
        self.source = ProfileKey(serverID: serverID, userID: userID)
        self.session = session
        self.measurement = PlayMeasurement()
        let dismissal = appState.requestPlayerDismissal
        self.isCurrent = {
            appState.requestPlayerDismissal == dismissal && appState.isAuthenticated && appState.profileKey == profile
                && dependencies.sessionRegistry.resolve(serverID: serverID) === session
                && session.detailUserID(appState: appState) == userID && authorized()
        }
    }

    func confirm() -> Bool {
        guard pending, isCurrent() else {
            cancel()
            return false
        }
        return true
    }

    func cancel() {
        pending = false
        measurement.cancel()
    }
}

extension View {
    func homeResumePlayer(_ launch: HomeResumeLaunch?) -> some View {
        overlay {
            if let request = launch {
                HomeResumePlayer(launch: request)
                    .modifier(SeriesRatingAfterPlayback(session: request.session, isPlaying: request.pending))
                    .environment(\.serverSession, request.session)
                    .id(ObjectIdentifier(request))
            }
        }
    }
}

private struct HomeResumePlayer: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @Environment(\.episodeRating) private var rating
    @Bindable var launch: HomeResumeLaunch

    var body: some View {
        let session = launch.session
        let item = launch.item
        let prefs = dependencies.playbackPreferences
        if appState.profileKey == launch.profile,
           dependencies.sessionRegistry.resolve(serverID: launch.source.serverID) === session,
           session.detailUserID(appState: appState) == launch.source.userID {
            PlayerLauncher(
                isPresented: $launch.pending, measurement: launch.measurement,
                item: launch.pending ? item : nil, startFromBeginning: launch.fromBeginning,
                playbackService: session.playbackService, itemService: session.itemService,
                userID: launch.source.userID, preferences: prefs, trackMemory: dependencies.trackSelectionMemory,
                spoilerPolicy: dependencies.spoilerPolicy(userID: launch.profile.userID),
                preferredMediaSourceID: VersionSelection(order: prefs.versionOrder).preferredSourceID(for: item),
                localDownload: launch.pending ? download : nil, downloadStore: dependencies.downloadStore,
                onFinishedMovie: rating?.source == launch.source ? rating?.finish : nil,
                directResume: launch.confirm
            )
            .allowsHitTesting(false)
            .onChange(of: appState.requestPlayerDismissal) { _, _ in launch.cancel() }
            .onDisappear { launch.cancel() }
        }
    }

    private var download: DownloadedItem? {
        let store = dependencies.downloadStore
        guard store.activeProfile == launch.profile, let copy = store.completedItem(launch.item.id),
              (copy.manifest.originServerID ?? launch.profile.serverID) == launch.source.serverID,
              (copy.manifest.originUserID ?? launch.profile.userID) == launch.source.userID else { return nil }
        return copy
    }

}

#if os(iOS)
/// Other autoplay routes still land on the normal detail page on close or minimize. During
/// the push, keep its first render and AVKit setup out of the navigation animation.
struct HomePlaybackDestination<Detail: View>: View {
    @ViewBuilder let detail: () -> Detail
    @State private var entered = false

    var body: some View {
        if entered {
            detail()
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(PlaybackArrival { entered = true })
                .titleDetailChrome()
                .hidesShellTabBar()
        }
    }

    /// SwiftUI onAppear runs before the first frame of the push. UIKit's
    /// viewDidAppear also handles nonanimated navigation and an interactive pop.
    private struct PlaybackArrival: UIViewControllerRepresentable {
        let arrived: () -> Void

        func makeUIViewController(context: Context) -> Controller {
            let controller = Controller()
            controller.arrived = arrived
            return controller
        }

        func updateUIViewController(_ controller: Controller, context: Context) {}

        final class Controller: UIViewController {
            var arrived: (() -> Void)?

            override func viewDidAppear(_ animated: Bool) {
                super.viewDidAppear(animated)
                arrived?()
                arrived = nil
            }
        }
    }
}
#endif

#if os(iOS) || os(tvOS)
struct HomeResumeCard: View {
    let item: JellyfinItem
    let imageURL: URL?
    let fallbackURL: URL?
    let showsSeriesArtwork: Bool
    let showsContentLogo: Bool
    let onOpen: (JellyfinItem) -> Void

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.playMediaItem) private var playMediaItem

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        #if os(tvOS)
        let tabletScale: CGFloat = 1
        #else
        let tabletScale: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 0.85 : 1
        #endif
        let width = metrics.landscapeSize.width * 1.32 * dependencies.appearancePreferences.cardScale * tabletScale
        let artworkSize = CGSize(width: width, height: width * 0.75)
        let shape = RoundedRectangle(cornerRadius: ArtworkCorner.radius)
        let footer = resumeFooter(artworkSize)
        FocusableCard(opensMenuOnHold: true, action: { onOpen(item) }, exposesButtonSemantics: true) { focused in
            MediaCard(item: item, imageURL: imageURL, fallbackURL: fallbackURL, style: .landscape,
                      isFocused: focused, showsSeriesArtwork: showsSeriesArtwork,
                      presentation: .imageOnly, artworkSize: artworkSize)
                #if os(tvOS)
                // Lift the whole tile, including the logo, progress and rounded edge.
                // The remote acts on the card, so the footer never takes its own focus.
                .overlay(alignment: .bottomLeading) {
                    footer
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .clipShape(shape)
                        .allowsHitTesting(false)
                }
                .overlay { shape.strokeBorder(.white.opacity(0.14)).allowsHitTesting(false) }
                #endif
        }
        .mediaContextMenu(for: item, open: onOpen)
        #if os(iOS)
        .overlay(alignment: .bottomLeading) { footer }
        .clipShape(shape)
        .overlay { shape.strokeBorder(.white.opacity(0.14)).allowsHitTesting(false) }
        #endif
    }

    private func resumeFooter(_ artworkSize: CGSize) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsContentLogo { MediaCardLogo(item: item, artworkSize: artworkSize) }
            controls
                .frame(minHeight: artworkSize.width * 0.20)
                .background {
                    Rectangle()
                        .fill(.regularMaterial)
                        .environment(\.colorScheme, .dark)
                        .overlay(.black.opacity(0.27))
                        .mask {
                            LinearGradient(stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.43)
                            ], startPoint: .top, endPoint: .bottom)
                        }
                        .allowsHitTesting(false)
                }
        }
    }

    private var controls: some View {
        let info = HomeResumeInfo(item: item)
        return HStack(spacing: 6) {
            #if os(tvOS)
            if playMediaItem != nil, PlayMediaItemAction.plays(item) {
                Image(systemName: "play.fill")
                    .font(.footnote.weight(.semibold))
                    .frame(width: 56, height: 56)
                    .accessibilityHidden(true)
            }
            #else
            if let playMediaItem, PlayMediaItemAction.plays(item) {
                Button {
                    playMediaItem(item)
                } label: {
                    Image(systemName: "play.fill")
                        .font(.footnote.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(info.actionTitle))
                .accessibilityIdentifier("home.resume.play")
            }
            #endif

            if let fraction = info.fraction {
                Capsule()
                    .fill(.white.opacity(0.28))
                    .frame(width: 34, height: 4)
                    .overlay(alignment: .leading) { Capsule().fill(.white).frame(width: 34 * fraction) }
                    .accessibilityLabel(Text(fraction, format: .percent.precision(.fractionLength(0))))
            }

            if !info.details.isEmpty {
                Text(verbatim: info.details)
                    .font(.caption.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            Spacer(minLength: 0)
            #if os(tvOS)
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .frame(width: 56, height: 56)
                .accessibilityHidden(true)
            #else
            MobileHomeMediaMenu(item: item, onOpen: onOpen)
            #endif
        }
        .foregroundStyle(.white)
    }
}

struct HomeResumeInfo {
    let item: JellyfinItem

    private var position: Int64 { item.userData?.playbackPositionTicks ?? 0 }
    var actionTitle: LocalizedStringResource { position > 0 ? "detail.resume" : "detail.play" }

    var fraction: Double? {
        if let fraction = ResumeIndicator.fraction(playedPercentage: item.userData?.playedPercentage,
                                                   playbackPositionTicks: position) {
            return fraction
        }
        guard position > 0, let total = item.runTimeTicks, total > 0 else { return nil }
        return min(1, Double(position) / Double(total))
    }

    var details: String {
        let episode = item.type == .episode
            ? EpisodeMetadataFormatter.seasonEpisode(season: item.parentIndexNumber, episode: item.indexNumber)
            : ""
        let duration = position > 0 ? item.resumeRemainingTicks : item.runTimeTicks
        return [episode, duration?.ticksToDurationDisplay ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: EpisodeMetadataFormatter.separator)
    }
}
#endif
