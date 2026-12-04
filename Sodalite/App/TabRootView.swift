import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct TabRootView: View {
    @State private var selectedTab: ShellTab = .home
    @State private var availableTabs: [AppTab] = AppTab.baseTabs
    /// Participants with Live TV, from the last tab probe (Sodalite#85).
    @State private var liveTVServerIDs: [String] = []
    /// Participants with a music library, active first (Sodalite#85).
    @State private var musicServerIDs: [String] = []
    /// Last requestContentReload this view answered, so a reappear does not re-probe a signal it
    /// already handled.
    @State private var lastHandledContentReload = 0

    /// serverDidSwitch value of the last completed tab probe. -1 so the first probe fires; a `.task` re-fire on reappear is a no-op while a real switch re-probes.
    @State private var lastProbedServerSwitch = -1
    /// Re-probe triggered by .loginDidComplete (add-server / add-profile authenticates via setAuthenticated WITHOUT bumping serverDidSwitch, so the serverDidSwitch probe never fires for the new server).
    @State private var loginProbeTask: Task<Void, Never>?
    /// Server the tabs currently on screen were probed for. Lets a login completion tell "another
    /// profile on THIS server" (nothing stale, leave the bar alone) from "another server" (the
    /// visible Live TV tab points at a backend that is gone). Sodalite#141.
    @State private var tabsProbedForServerID: String?
    /// The shell as it stood before a profile switch that has not changed it yet, kept so a tab set
    /// arriving from the login probe one or more updates later is still judged against it. Dropped
    /// once the viewer navigates: after that a tab appearing is their own doing.
    @State private var switchOrigin: ProfileShellLayout?
    /// The tab set the bar is showing, published together with the selection that goes with it
    /// (Sodalite#169). A bar that gains tabs in one update and moves its selection in the next leaves
    /// the newly selected page blank on tvOS: its content appears and disappears in the same pass and
    /// stays gone until the viewer leaves the tab and comes back (measured on the tvOS 27 simulator,
    /// the same switch published in one update lands intact). nil until the first change.
    @State private var presentedTabs: [ShellTab]?
    /// Identity of the Settings content, bumped by a profile switch that pops its stack or lands on Home.
    @State private var settingsEpoch = 0
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @Environment(\.appearanceTheme) private var appearanceTheme
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @State private var showDownloads = false
    /// Profiles remembered for the active server, for ActiveUserBadge. Read here because this view is
    /// always on screen and the badge is not until it knows the count (Sodalite#169).
    @State private var rememberedProfileCount = 0
    #if os(iOS)
    var isPresentingAppCover = false
    @State private var profileDestination: MobileProfileDestination?
    @State private var profileSwitchError: String?
    @State private var pushStacks = TabPushStacks()
    static let mobileTabs: [AppTab] = [.home, .mediaLibrary, .catalog, .liveTV, .search]
    #endif

    private var appearance: AppearancePreferences {
        dependencies.appearancePreferences
    }

    #if !os(tvOS)
    @ViewBuilder
    private func tabLabel(_ tab: ShellTab) -> some View {
        Label {
            tab.title
        } icon: {
            // .monochrome strips the baked white that "tv" renders hierarchically, which would override the tint and leave that icon gray.
            Image(systemName: tab.systemImage)
                .symbolRenderingMode(.monochrome)
        }
    }

    /// Pending-approval count for the Catalog tab badge; nil for other tabs or a zero count (a
    /// `.badge(0)` renders nothing).
    private func catalogBadgeCount(_ tab: ShellTab) -> Int? {
        guard tab == .catalog else { return nil }
        let count = dependencies.pendingRequestsMonitor.pendingApprovalCount ?? 0
        return count > 0 ? count : nil
    }
    #endif

    private var displayedTabs: [ShellTab] {
        #if os(iOS)
        // Keep the profile's visibility choices, including a Catalog hidden behind the parental PIN.
        Self.mobileTabs.filter { !$0.isHideable || !appearance.isTabHidden($0) }.map(ShellTab.app)
        #else
        var tabs = AppTab.withDownloads(availableTabs, hasDownloads: showsDownloadsTab)
            .filter { !appearance.isTabHidden($0) }
        #if os(tvOS)
        tabs = AppTab.withProfiles(tabs, hasProfiles: rememberedProfileCount > 1)
        #elseif os(macOS)
        // The Mac keeps Settings in its own window (Cmd-,), see MacSettingsWindowContent.
        tabs = tabs.filter { $0 != .settings }
        #endif
        var shellTabs = tabs.map(ShellTab.app)
        #if os(tvOS)
        let libraries = appearance.pinnedLibraryTabs.filter(pinIsReachable).map(ShellTab.library)
        shellTabs.insert(contentsOf: libraries, at: shellTabs.firstIndex(of: .mediaLibrary).map { $0 + 1 } ?? 0)
        #endif
        return TabOrder.arrange(shellTabs, by: appearance.tabOrder)
        #endif
    }

    private var tabsOnScreen: [ShellTab] {
        presentedTabs ?? displayedTabs
    }

    private var profileCountIdentity: String {
        "\(appState.activeServer?.id ?? "")|\(appState.activeUser?.id ?? "")|\(appState.serverDidSwitch)"
    }

    private var shellLayout: ProfileShellLayout {
        ProfileShellLayout(profile: appState.profileKey, tabs: displayedTabs, style: appearance.navigationStyle)
    }

    #if !os(tvOS)
    /// The bar writes the selection again when the open tab is tapped, which is the only sign of a
    /// second tap SwiftUI gives. On Search that tap focuses the field (Sodalite#209).
    private var tabSelection: Binding<ShellTab> {
        Binding {
            selectedTab
        } set: { tab in
            #if os(iOS)
            if tab == .search && selectedTab == .search {
                appState.requestSearchFieldFocus += 1
            }
            #endif
            selectedTab = tab
        }
    }

    private var tabShell: some View {
        TabView(selection: tabSelection) {
            ForEach(tabsOnScreen, id: \.self) { tab in
                #if os(iOS)
                Tab(value: tab) {
                    tabContent(for: tab)
                        .environment(\.shellPageIsShown, selectedTab == tab && !isPresentingAppCover
                                     && profileDestination == nil && !showDownloads)
                        .tint(appearanceTheme.palette.control.color)
                } label: {
                    tabLabel(tab)
                }
                .badge(catalogBadgeCount(tab) ?? 0)
                #else
                if tab == .search {
                    Tab(value: tab, role: .search) {
                        tabContent(for: tab)
                            .environment(\.shellPageIsShown, selectedTab == tab)
                    } label: {
                        tabLabel(tab)
                    }
                } else {
                    Tab(value: tab) {
                        tabContent(for: tab)
                            .environment(\.shellPageIsShown, selectedTab == tab)
                    } label: {
                        tabLabel(tab)
                    }
                    .badge(catalogBadgeCount(tab) ?? 0)
                }
                #endif
            }
        }
    }
    #endif

    /// tvOS offers two shells because they are a different layout rather than a different skin: the
    /// sidebar hands its screens the full height the top bar reserves for itself. Flipping the
    /// choice changes this view's type, so the whole shell is rebuilt and every tab page starts
    /// fresh. That is why the settings screen commits the change on the way out, not under focus.
    ///
    /// Both tvOS shells are Sodalite's own. The system sidebar cannot be tinted (Apple DTS:
    /// "navigation controls are monochromatic", developer.apple.com/forums/thread/795226), and the
    /// system top bar caps its pill at 1252pt, which cut off the last of six German tabs.
    @ViewBuilder
    private var styledTabShell: some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad {
            tabShell
                .tint(.primary)
                .tabViewStyle(.sidebarAdaptable)
                .defaultAdaptableTabBarPlacement(.tabBar)
        } else {
            tabShell
                .tint(.primary)
                .tabViewStyle(.tabBarOnly)
        }
        #elseif os(macOS)
        tabShell
            .tabViewStyle(.sidebarAdaptable)
            .background(MacSidebarToggleRepair())
        #else
        Group {
            if appearance.navigationStyle == .sidebar {
                SidebarShell(tabs: tabsOnScreen, selectedTab: $selectedTab) { tab in
                    tabContent(for: tab)
                }
            } else {
                TopBarShell(tabs: tabsOnScreen, selectedTab: $selectedTab) { tab in
                    tabContent(for: tab)
                }
            }
        }
        .background {
            AppBackgroundView(style: appearanceTheme.background)
        }
        #endif
    }

    var body: some View {
        styledTabShell
        // Fresh TabView (fresh UITabBar) when the active server changes while TabRootView stays mounted (deleting the active server auto-promotes a survivor; isAuthenticated never drops, so the view isn't recreated). A fresh bar reads the tinted appearance at creation. NOT bumped on detail return: detail immersion now alpha-hides the bar instead of removing it, so the bar is never re-templated gray and never needs a rebuild.
        .id(appState.activeServer?.id)
        #if os(macOS)
        .overlay(alignment: .topTrailing) {
            ActiveUserBadge(rememberedCount: rememberedProfileCount,
                            onTap: { appState.requestProfilePicker = true })
        }
        #endif
        #if os(iOS)
        .sheet(isPresented: $showDownloads) {
            DownloadsView(onClose: { showDownloads = false })
                .background { AppBackgroundView(style: appearanceTheme.background) }
        }
        .sheet(item: $profileDestination) { destination in
            if destination == .quickConnect {
                MobileQuickConnectSheet()
            } else if destination == .reviews {
                if let profile = dependencies.activeProfileRef() {
                    MobileReviewsFeedSheet(profile: profile)
                }
            } else {
                SettingsView(onClose: { profileDestination = nil }, initialMobilePage: settingsPage(for: destination))
                    .id(settingsEpoch)
                    .parentalGateHost(Self.settingsGateHost)
                    .themedPresentationBackground()
                    .presentationSizing(.page)
            }
        }
        // The claim is released from the sheet's own state, not from the content's onDisappear:
        // a fullScreenCover takes the content off screen too, so that callback cannot tell a
        // closed sheet from the PIN prompt it just raised.
        .onChange(of: profileDestination) { _, destination in
            if destination == nil { dependencies.parentalGate.popPresenter(Self.settingsGateHost) }
        }
        .alert("profile.switch.failed.title", isPresented: Binding(
            get: { profileSwitchError != nil }, set: { if !$0 { profileSwitchError = nil } }
        )) {
            Button("common.ok", role: .cancel) {}
        } message: {
            Text(profileSwitchError ?? "")
        }
        #endif
        // Foreground Siri Remote play/pause arrives via the responder chain (not MPRemoteCommandCenter), so toggle music here when a track is active.
        .onPlayPauseCommandCompat {
            let coordinator = dependencies.musicPlaybackCoordinator
            if coordinator.currentItem != nil {
                LogTap.shared.note("[NowPlaying] onPlayPauseCommand (tab bar, in-app)")
                coordinator.togglePlayPause()
            }
        }
        // Keyed on identity changes, not read per body, to keep the keychain read cheap. serverDidSwitch
        // is folded in so a same-user server change still re-reads.
        .task(id: profileCountIdentity) {
            refreshRememberedProfileCount()
        }
        .task(id: appState.serverDidSwitch) {
            // The shell survives server switches. Refresh the external guide sources and the optional Music tab.
            let signal = appState.serverDidSwitch
            guard signal != lastProbedServerSwitch else { return }
            let isServerSwitch = lastProbedServerSwitch != -1
            let previousSignal = lastProbedServerSwitch
            lastProbedServerSwitch = signal
            // Latch up front against re-entrant double-probe, but give it back on cancellation (view disappears mid-probe), else the reappear re-fire hits the guard and the Live TV / Music tabs stay missing for the session.
            defer {
                if Task.isCancelled, lastProbedServerSwitch == signal {
                    lastProbedServerSwitch = previousSignal
                }
            }
            if isServerSwitch {
                let base = AppTab.baseTabs
                availableTabs = base
                liveTVServerIDs = []
                musicServerIDs = []
                if let tab = selectedTab.appTab, !base.contains(tab) {
                    selectedTab = .home
                }
            }

            // Probe both optional tabs then publish the tab set in ONE assignment. Two separate insertions rebuilt the bar twice, stranding the earlier item (Live TV) on tvOS's gray icon template; one atomic rebuild tints every item uniformly.
            await probeOptionalTabs { signal == lastProbedServerSwitch }
        }
        // Adding a server (or another profile) authenticates through LoginView -> setAuthenticated, which changes the active server WITHOUT bumping serverDidSwitch, so the probe above never re-fires for the new backend. Re-probe here, else the previous server's Live TV / Music tabs linger and tapping a Live TV tab on a server without Live TV crashes.
        .onReceive(NotificationCenter.default.publisher(for: .loginDidComplete)) { _ in
            loginProbeTask?.cancel()
            loginProbeTask = Task { await recomputeOptionalTabsAfterLogin() }
        }
        // The server is back within a running session (Sodalite#122). Both probes below fail while it
        // is unreachable, so the launch decided "no Live TV, no Music" and the serverDidSwitch latch
        // meant it never asked again: the two tabs stayed gone until the app was force-quit. Answered
        // here rather than by loosening that latch, which guards a device-verified path.
        // Sodalite#81: the Downloads a profile sees are its own, so the store follows every switch.
        .task(id: appState.profileKey) {
            dependencies.activateDownloads()
            #if os(iOS)
            if let profile = appState.profileKey {
                _ = try? await dependencies.sessionRegistry.active.loadReviewRatings(for: profile)
            }
            #endif
        }
        .task(id: appState.requestContentReload) {
            let signal = appState.requestContentReload
            guard signal > 0, signal != lastHandledContentReload else { return }
            lastHandledContentReload = signal
            defer {
                if Task.isCancelled, lastHandledContentReload == signal {
                    lastHandledContentReload = 0
                }
            }
            await recoverOptionalTabs()
        }
        // Combining turned on, a server excluded, or a secondary moved to an address that answers (Sodalite#85).
        .onChange(of: dependencies.sessionRegistry.participantsRevision) { _, _ in
            loginProbeTask?.cancel()
            loginProbeTask = Task { await recoverOptionalTabs() }
        }
        .onChange(of: dependencies.sessionRegistry.routesRevision) { _, _ in
            loginProbeTask?.cancel()
            loginProbeTask = Task { await recoverOptionalTabs() }
        }
        // One handler for the tab set and the selection, so both reach the bar in the same update
        // (see presentedTabs). Keyed on the DISPLAYED set, not the probed one: a tab the user switched
        // off changes no bar, and switching one back on inserts an item that needs the same re-tint as
        // a probed insertion.
        .onChange(of: appState.requestedTab) { _, requested in
            guard let requested else { return }
            appState.requestedTab = nil
            if tabsOnScreen.contains(.app(requested)) {
                selectedTab = .app(requested)
                return
            }
            #if os(iOS)
            if requested == .downloads { showDownloads = true }
            else if requested == .settings { profileDestination = .settings }
            #endif
        }
        .onChange(of: shellLayout) { old, new in
            let armed = switchOrigin
            let result = ProfileShellLayout.resolveSwitch(previous: old, current: new, armedOrigin: armed)
            switchOrigin = result.origin
            let landing = ProfileShellLayout.landingTab(
                current: selectedTab, tabs: new.tabs, landsOnHome: result.landsOnHome)
            presentedTabs = new.tabs
            if landing != selectedTab {
                selectedTab = landing
            }
            // The Settings stack is kept across a switch so a viewer who stays in Settings returns to
            // the screen they started from (#141). A switch that lands on Home has taken them out of
            // it, and the profile list they left open greeted them on the next visit instead of the
            // Settings root (Sodalite#169). One update later, not in this one: rebuilding the page
            // the bar is leaving in the same update as the landing left the bar's selection on the
            // old index, Catalog lit while Home was on screen (reproduced on the tvOS 27 simulator).
            if result.landsOnHome {
                DispatchQueue.main.async {
                    settingsEpoch &+= 1
                }
            }
            if let before = old.profile, let after = new.profile, old.profile != new.profile {
                LogTap.shared.note(
                    "[ProfileSettings] switch \(before.fingerprint) -> \(after.fingerprint), "
                    + "shell changed: \(result.landsOnHome ? "yes" : "not yet, waiting for the tab probe")")
            } else if result.landsOnHome, let origin = armed?.profile {
                LogTap.shared.note(
                    "[ProfileSettings] the shell changed after the switch from \(origin.fingerprint), landing on Home")
            }
        }
        .onChange(of: selectedTab) { _, _ in
            // The viewer moved, so the switch is over: a later tab change is theirs, not its.
            switchOrigin = nil
            // A profile forgotten on the profile tab changes no identity, so the count is re-read
            // on the way out, and the tab goes once only one profile is left.
            refreshRememberedProfileCount()
        }
        .onChange(of: appState.profileKey) { old, new in
            if ProfileShellLayout.switchResetsSettings(
                from: old, to: new,
                escapesGated: dependencies.parentalGateRequiredForSessionAction()
            ) {
                settingsEpoch &+= 1
            }
            // A same-server switch raises neither serverDidSwitch nor loginDidComplete. Shares the
            // login probe's task, so an add-profile login that follows replaces this one.
            if ProfileShellLayout.switchReprobesOptionalTabs(from: old, to: new) {
                loginProbeTask?.cancel()
                loginProbeTask = Task { await recoverOptionalTabs() }
            }
        }
    }

    /// The profile tab keeps one identity: a pick there switches the profile and leaves the tab in
    /// the same update, and re-identifying the page the bar is leaving in that update strands the
    /// bar's selection on the old index (Sodalite#169). It re-reads its cards on appear anyway.
    private func contentIdentity(for tab: ShellTab) -> AnyHashable {
        switch tab.appTab {
        case .settings?: AnyHashable(settingsEpoch)
        case .profiles?: AnyHashable(appState.activeServer?.id)
        default: AnyHashable(appState.profileKey)
        }
    }

    private func refreshRememberedProfileCount() {
        rememberedProfileCount = appState.activeServer.map {
            dependencies.listRememberedUsers(serverID: $0.id).count
        } ?? 0
    }

    /// Re-evaluates the optional Live TV / Music tabs for the now-active server after a login completion, then publishes only a real change.
    ///
    /// The stale-tab drop is conditional, and that is the whole point of Sodalite#141: it costs the
    /// Settings tab its navigation stack (device-verified in Sodalite#62), so it is paid only where
    /// it buys something. Adding a SERVER leaves a Live TV tab pointing at a backend that is gone,
    /// and tapping it crashes the EPG stack, so there the teardown is worth the stack. Adding
    /// another PROFILE on the same server has nothing stale to drop, and the teardown stranded the
    /// user on the settings root instead, after the add-profile focus push had already aimed at the
    /// screen it removed.
    @MainActor
    private func recomputeOptionalTabsAfterLogin() async {
        if let base = OptionalTabPolicy.setToPublishBeforeLoginProbe(
            onScreen: availableTabs,
            probedServerID: tabsProbedForServerID,
            activeServerID: appState.activeServer?.id
        ) {
            availableTabs = base
            if let tab = selectedTab.appTab, !base.contains(tab) {
                selectedTab = .home
            }
        }
        await probeOptionalTabs()
    }

    /// Re-probes the optional tabs after an outage hid them, and publishes only if the answer changed.
    ///
    /// Never clears to the base set first: nothing here is stale, it is missing, and dropping tabs
    /// that are already showing would rebuild the bar for a signal that usually changes nothing
    /// (Sodalite#122). The login probe now makes the same trade for the same reason whenever the
    /// server did not change (Sodalite#141); the server switch is the one site that still clears
    /// unconditionally, because there the tabs on screen belong to a backend that is gone.
    @MainActor
    private func recoverOptionalTabs() async {
        await probeOptionalTabs()
    }

    /// Probes external guide and music sources, then publishes the tab set in a single assignment. Drops its answer when the task was cancelled, `isCurrent` says a
    /// newer probe took over, or the profile it asked for is no longer the active one (audit SHELL-R203).
    @MainActor
    private func probeOptionalTabs(isCurrent: @escaping () -> Bool = { true }) async {
        guard let userID = dependencies.activeUserID else { return }
        let profile = dependencies.activeProfileRef()
        let stillCurrent = { !Task.isCancelled && isCurrent() && dependencies.isActiveProfile(profile) }

        let liveIDs = await dependencies.liveTVServerIDs(activeUserID: userID, previouslyCapable: Set(liveTVServerIDs))
        guard stillCurrent() else { return }
        let musicIDs = await dependencies.musicServerIDs(activeUserID: userID, previouslyCapable: Set(musicServerIDs))
        guard stillCurrent() else { return }

        liveTVServerIDs = liveIDs
        musicServerIDs = musicIDs
        tabsProbedForServerID = appState.activeServer?.id
        if let tabs = OptionalTabPolicy.setToPublishAfterProbe(
            onScreen: availableTabs,
            hasMusic: !musicIDs.isEmpty
        ) {
            availableTabs = tabs
        }
    }

    #if os(iOS)
    /// Identifies the Settings sheet as the Guardian-PIN presenter while it is up.
    private static let settingsGateHost = "settings.sheet"
    #endif

    @ViewBuilder
    private func tabContent(for tab: ShellTab) -> some View {
        Group {
            switch tab {
            case .library(let pin):
                #if os(tvOS) || os(iOS)
                libraryTabContent(pin)
                #else
                EmptyView()
                #endif
            case .app(let appTab):
                appTabContent(appTab)
            }
        }
        // Every tab's screens hold the profile they were built for (Live TV captures its user id
        // once, Search its results), so a switch rebuilds them. Settings keeps its stack unless the
        // switch has to take away what the previous profile unlocked, see switchResetsSettings.
        .id(contentIdentity(for: tab))
        // The verdict is measured once for the whole app, so it is consumed once for the whole app
        // (Sodalite#126). Inside the tab content, never over the tab bar: the fix for the case that
        // has one is in Settings, and the bar is the way there.
        .serverStatusBanner()
        #if os(iOS)
        .environment(\.detailCoverStack, pushStacks.stack(for: tab))
        .environment(\.horizontalSizeClass, hSizeClass)
        #endif
        #if !os(tvOS)
        .background {
            AppBackgroundView(style: appearanceTheme.background)
        }
        #endif
    }

    @ViewBuilder
    private func appTabContent(_ tab: AppTab) -> some View {
        switch tab {
        case .home:
            #if os(iOS)
            HomeView(profileControls: profileControls(), onConnectSeerr: { openProfileDestination(.seerr) })
            #else
            HomeView()
            #endif
        case .mediaLibrary:
            #if os(iOS) || os(tvOS)
            HomeView(showsLibrary: true)
            #else
            EmptyView()
            #endif
        case .liveTV:
            // Selection is passed rather than inferred from onAppear: a tab that is not selected
            // keeps its content in the hierarchy, so its clocks have to be told (#96).
            #if os(macOS) || os(iOS)
            // Every other tab roots its own stack; this one did not need one while its program
            // pages were covers, and on the Mac and iOS they are pushes (see detailCover).
            ThemeNavigationStack {
                LiveTVTabView(isTabSelected: selectedTab == .liveTV, capableServerIDs: liveTVServerIDs)
                    .id(appState.profileKey)
            }
            #else
            LiveTVTabView(isTabSelected: selectedTab == .liveTV, capableServerIDs: liveTVServerIDs)
                .id(appState.profileKey)
                .reservesShellBar()
            #endif
        case .catalog:
            #if os(iOS)
            CatalogView(profileControls: profileControls())
            #else
            CatalogView()
            #endif
        case .search:
            SearchView()
        case .music:
            #if os(iOS)
            EmptyView()
            #else
            MusicHomeView(capableServerIDs: musicServerIDs)
            #endif
        case .downloads:
            #if !os(tvOS)
            DownloadsView()
            #else
            EmptyView()
            #endif
        case .settings:
            SettingsView()
        case .profiles:
            #if os(tvOS)
            if let server = appState.activeServer {
                // Picking a profile, or the active one, is done with this tab: back to Home.
                LaunchProfilePickerView(server: server, context: .chooser,
                                        onFinished: { selectedTab = .home })
            }
            #else
            EmptyView()
            #endif
        }
    }

    #if os(tvOS) || os(iOS)
    /// A pinned library is reachable while its server is: the active one, or a combined participant.
    private func pinIsReachable(_ pin: PinnedLibraryTab) -> Bool {
        guard let serverID = pin.serverID, serverID != appState.activeServer?.id else { return true }
        return dependencies.sessionRegistry.participants.contains { $0.server?.id == serverID }
    }

    /// The grid a My Media tile opens, as the root of its own tab.
    private func libraryTabContent(_ pin: PinnedLibraryTab) -> some View {
        let library = pin.library
        let session = dependencies.sessionRegistry.session(forServerID: pin.serverID)
        let grouping = HomeRowConfig.collectionGrouping(scope: appState.profileKey?.storageScope ?? "")
        let identity = session.isActive
            ? appState.cacheIdentity ?? CacheIdentity(serverID: "", userID: "")
            : CacheIdentity(serverID: session.server?.id ?? "", userID: session.userID)
        return ThemeNavigationStack {
            FilteredGridView(
                title: pin.name,
                query: MyMediaLibraries.gridQuery(for: library, grouping: grouping),
                cacheScope: FilterCacheScope(
                    key: FilterCacheKey.Home.library(id: pin.libraryID, grouping: grouping),
                    identity: identity
                ),
                sortScope: appState.profileKey.map {
                    LibrarySortScope.library(id: pin.libraryID, scope: $0.storageScope)
                },
                hidesAudioPlaylists: MyMediaLibraries.hidesAudioPlaylists(library.libraryType),
                isTabRoot: true
            )
        }
        .environment(\.serverSession, session.isActive ? nil : session)
    }
    #endif

    private var showsDownloadsTab: Bool {
        #if os(macOS)
        !dependencies.downloadStore.items.isEmpty
        #else
        false
        #endif
    }

    #if os(iOS)
    static let profileChromeHeight = MobileTabProfileControls.diameter + 10

    private func profileControls() -> MobileTabProfileControls {
        MobileTabProfileControls(
            onOpen: openProfileDestination,
            onSwitchUser: selectProfile
        )
    }

    private func settingsPage(for destination: MobileProfileDestination) -> MobileSettingsPage? {
        switch destination {
        case .account: .account
        case .profiles: .profiles
        case .statistics: .statistics
        case .seerr: .seerr
        case .settings, .quickConnect, .reviews: nil
        }
    }

    private func openProfileDestination(_ destination: MobileProfileDestination) {
        guard destination == .profiles || destination == .quickConnect,
              dependencies.parentalGateRequiredForSessionAction() else {
            profileDestination = destination
            return
        }
        let profile = dependencies.activeProfileRef()
        Task {
            guard await dependencies.parentalGate.challenge(reason: .openParentalSettings),
                  dependencies.isActiveProfile(profile) else { return }
            profileDestination = destination
        }
    }

    private func selectProfile(_ user: RememberedUser) {
        guard let server = appState.activeServer, user.serverID == server.id else { return }
        let current = dependencies.activeProfileRef()
        Task {
            if dependencies.parentalGateRequired(forActivatingUserID: user.id, serverID: server.id) {
                let reason = dependencies.parentalGateReason(forActivatingUserID: user.id, serverID: server.id)
                guard await dependencies.parentalGate.challenge(reason: reason) else { return }
            }
            guard dependencies.isActiveProfile(current) else { return }
            do {
                try dependencies.activateRememberedProfile(user, on: server)
            } catch {
                profileSwitchError = ErrorText.user(for: error)
            }
        }
    }
    #endif
}

#if os(tvOS)
struct TVProfileButton: View {
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies

    var body: some View {
        if let user = appState.activeUser {
            Button {
                appState.requestProfilePicker = true
            } label: {
                ProfileAvatar(
                    name: user.name,
                    url: dependencies.activeProfileAvatarURL(userID: user.id, tag: user.primaryImageTag),
                    diameter: 48,
                    font: .system(size: 21, weight: .semibold),
                    fill: AnyShapeStyle(Color.primary.opacity(0.12)),
                    textStyle: AnyShapeStyle(.primary)
                )
                .frame(width: 62, height: 62)
                .foregroundStyle(.primary)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel(Text("settings.profile.title"))
            .accessibilityValue(Text(verbatim: user.name))
            .accessibilityIdentifier("mediaflow.profile")
        }
    }
}
#endif

#if os(iOS)
struct MobileTabProfileControls: View {
    let onOpen: (MobileProfileDestination) -> Void
    let onSwitchUser: (RememberedUser) -> Void

    private static let scale: CGFloat = 0.9
    static let diameter: CGFloat = 54 * scale
    static var usesToolbar: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var showsMenu = false

    var body: some View {
        if Self.usesToolbar {
            profileButton
        } else {
            profileButton
                .padding(.trailing, LayoutMetrics.current(horizontalSizeClass).rowInset)
                .padding(.top, verticalSizeClass == .compact ? 10 : 6)
        }
    }

    private var profileButton: some View {
        Button { showsMenu.toggle() } label: {
            Group {
                if let user = appState.activeUser {
                    ProfileAvatar(
                        name: user.name,
                        url: dependencies.activeProfileAvatarURL(userID: user.id, tag: user.primaryImageTag),
                        diameter: 48 * Self.scale,
                        font: .system(size: 18 * Self.scale, weight: .semibold),
                        fill: AnyShapeStyle(.white.opacity(0.18)),
                        textStyle: AnyShapeStyle(.white)
                    )
                    .background(Color(red: 0.17, green: 0.19, blue: 0.22), in: Circle())
                } else {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 38 * Self.scale))
                        .foregroundStyle(.primary)
                }
            }
            .frame(width: Self.diameter, height: Self.diameter)
            .glassEffect(.regular.interactive(), in: .circle)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("settings.profile.title"))
        .accessibilityIdentifier("mediaflow.profile")
        .popover(isPresented: $showsMenu, arrowEdge: .top) {
            MobileProfileMenu(onOpen: { destination in
                showsMenu = false
                onOpen(destination)
            }, onSwitchUser: { user in
                showsMenu = false
                onSwitchUser(user)
            })
        }
    }

}

extension View {
    @ViewBuilder
    func tabletProfileToolbar(_ controls: MobileTabProfileControls?) -> some View {
        if MobileTabProfileControls.usesToolbar, let controls {
            navigationBarTitleDisplayMode(.inline)
                .hidesToolbarBackground()
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        controls
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
        } else {
            self
        }
    }
}
#endif
