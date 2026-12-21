import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct TabRootView: View {
    var canLaunchYearRecap = false

    private struct RecapPresentation: Identifiable {
        let id: StatisticsIdentity
        let report: YearRecapReport?
    }

    @State private var yearRecap: RecapPresentation?
    @Environment(\.performanceRootAvailable) private var performanceRootAvailable
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab: ShellTab = .home
    @State private var catalogDestination: CatalogDestination?
    @State private var availableTabs: [AppTab] = AppTab.baseTabs
    /// Participants with Live TV, from the last tab probe (upstream #85).
    @State private var liveTVServerIDs: [String] = []
    #if os(macOS)
    /// Participants with a music library, active first (upstream #85).
    @State private var musicServerIDs: [String] = []
    #endif
    /// Last requestContentReload this view answered, so a reappear does not re-probe a signal it
    /// already handled.
    @State private var lastHandledContentReload = 0

    /// serverDidSwitch value of the last completed tab probe. -1 so the first probe fires; a `.task` re-fire on reappear is a no-op while a real switch re-probes.
    @State private var lastProbedServerSwitch = -1
    /// Re-probe triggered by .loginDidComplete (add-server / add-profile authenticates via setAuthenticated WITHOUT bumping serverDidSwitch, so the serverDidSwitch probe never fires for the new server).
    @State private var loginProbeTask: Task<Void, Never>?
    /// Server the tabs currently on screen were probed for. Lets a login completion tell "another
    /// profile on THIS server" (nothing stale, leave the bar alone) from "another server" (the
    /// visible Live TV tab points at a backend that is gone). upstream #141.
    @State private var tabsProbedForServerID: String?
    /// The shell as it stood before a profile switch that has not changed it yet, kept so a tab set
    /// arriving from the login probe one or more updates later is still judged against it. Dropped
    /// once the viewer navigates: after that a tab appearing is their own doing.
    @State private var switchOrigin: ProfileShellLayout?
    /// The tab set the bar is showing, published together with the selection that goes with it
    /// (upstream #169). A bar that gains tabs in one update and moves its selection in the next leaves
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
    /// always on screen and the badge is not until it knows the count (upstream #169).
    @State private var rememberedProfileCount = 0
    #if os(iOS)
    var isPresentingAppCover = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var mobileProfileMenuAnchor: CGRect?
    @State private var isProfileSheetVisible = false
    @State private var kinopoiskHandoff: KinopoiskHandoff?
    @State private var pushStacks = TabPushStacks()
    @State private var libraryDownloadsRequest: UUID?
    static let mobileTabs: [AppTab] = [.home, .mediaLibrary, .catalog, .liveTV, .search]
    #elseif os(tvOS)
    @State private var televisionProfileMenu: TelevisionProfileMenuAnchor?
    @State private var pendingProfileSelection: ProfileMenuSelection?
    #endif
    #if os(iOS) || os(tvOS)
    @State private var profileDestination: MobileProfileDestination?
    @State private var profileSwitchError: String?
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
        var tabs = availableTabs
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

    private var readyShellProfile: ProfileKey? {
        #if os(iOS)
        guard !isProfileSheetVisible, yearRecap == nil, !isPresentingAppCover, !showDownloads else { return nil }
        #endif
        guard performanceRootAvailable, scenePhase == .active, tabsOnScreen == shellLayout.tabs,
              tabsOnScreen.contains(selectedTab) else { return nil }
        return appState.profileKey
    }

    private var automaticRecapIdentity: StatisticsIdentity? {
        guard canLaunchYearRecap, scenePhase == .active, yearRecap == nil, !showDownloads,
              selectedTab == .home, !dependencies.isRestoringSeerrForActiveProfile else { return nil }
        #if os(iOS) || os(tvOS)
        guard profileDestination == nil, profileSwitchError == nil else { return nil }
        #endif
        #if os(iOS)
        guard !isPresentingAppCover, !isProfileSheetVisible, mobileProfileMenuAnchor == nil,
              !pushStacks.stack(for: .home).isPushed, appState.pendingKinopoiskImport == nil,
              appState.requestedLibraryDownloads == nil else { return nil }
        #elseif os(tvOS)
        guard televisionProfileMenu == nil, pendingProfileSelection == nil else { return nil }
        #endif
        return StatisticsIdentity(appState: appState, dependencies: dependencies)
    }

    private func prepareYearRecap() async {
        guard let identity = automaticRecapIdentity,
              dependencies.yearRecapLaunch.shouldCheck(identity.profile) else { return }
        let current: @MainActor () -> Bool = { [appState, dependencies] in
            identity.isCurrent(appState: appState, dependencies: dependencies)
        }
        let year = YearRecapCalendar.year(at: .now)
        let source = JellyfinStatisticsService(client: dependencies.jellyfinClient, profile: identity.profile, isCurrent: current)
        guard let report = await dependencies.yearRecapLaunch.prepare(profile: identity.profile, year: year,
                source: source, isCurrent: current), automaticRecapIdentity == identity,
              year == YearRecapCalendar.year(at: .now) else { return }
        yearRecap = RecapPresentation(id: identity, report: report)
    }

    private func recapContent(_ presentation: RecapPresentation) -> some View {
        let identity = presentation.id
        let current: @MainActor () -> Bool = { [appState, dependencies] in
            identity.isCurrent(appState: appState, dependencies: dependencies)
        }
        let source = JellyfinStatisticsService(client: dependencies.jellyfinClient, profile: identity.profile, isCurrent: current)
        return YearRecapView(source: source, isSessionCurrent: current, initialReport: presentation.report,
                             onClose: { yearRecap = nil })
    }

    private var shellLayout: ProfileShellLayout {
        ProfileShellLayout(profile: appState.profileKey, tabs: displayedTabs, style: appearance.navigationStyle)
    }

    #if !os(tvOS)
    /// The bar writes the selection again when the open tab is tapped, which is the only sign of a
    /// second tap SwiftUI gives. On Search that tap focuses the field (upstream #209).
    private var tabSelection: Binding<ShellTab> {
        Binding {
            selectedTab
        } set: { tab in
            #if os(iOS)
            if tab == .search && selectedTab == .search {
                appState.requestSearchFieldFocus += 1
            }
            #endif
            #if os(macOS)
            if tab == .downloads, selectedTab != tab { PerformanceIntervals.shared.begin(.downloads) }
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
                                     && !isProfileSheetVisible && yearRecap == nil && !showDownloads)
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
    /// Both tvOS shells are Mediaflow's own. The system sidebar cannot be tinted (Apple DTS:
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
                TopBarShell(tabs: tabsOnScreen, selectedTab: $selectedTab,
                            isProfileOverlayPresented: televisionProfileMenu != nil || profileDestination != nil || yearRecap != nil,
                            onOpenCatalogSearch: { catalogDestination = .search }) { tab in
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
        .onChange(of: readyShellProfile, initial: true) { _, profile in
            if let profile { PerformanceIntervals.shared.shellReady(for: profile) }
        }
        #if os(macOS)
        .overlay(alignment: .topTrailing) {
            let profile = ActiveUserBadge(rememberedCount: rememberedProfileCount,
                                          onTap: { appState.requestProfilePicker = true })
            if selectedTab == .catalog, appState.isSeerrConnected, catalogDestination == nil {
                HStack(spacing: 8) {
                    CatalogSearchButton { catalogDestination = .search }
                        .offset(y: ActiveUserBadge.verticalOffset)
                    profile
                }
                .fixedSize(horizontal: true, vertical: false)
                .padding(.trailing, rememberedProfileCount > 1 ? 0 : 6)
            } else {
                profile
            }
        }
        #endif
        #if os(iOS)
        .accessibilityHidden(mobileProfileMenuAnchor != nil)
        .overlay { mobileProfileMenuOverlay }
        .onChange(of: isPresentingAppCover) { _, isPresented in
            if isPresented { mobileProfileMenuAnchor = nil }
        }
        .sheet(isPresented: $showDownloads, onDismiss: {
            appState.spotlightWaitingForSheet = nil
            if selectedTab != .mediaLibrary { PerformanceIntervals.shared.finish(.downloads, .cancelled) }
        }) {
            DownloadsView(onClose: { showDownloads = false })
                .background { AppBackgroundView(style: appearanceTheme.background) }
        }
        .sheet(item: $profileDestination, onDismiss: {
            appState.spotlightWaitingForSheet = nil
            isProfileSheetVisible = false
            if profileDestination == nil { kinopoiskHandoff = nil }
        }) { destination in
            profileDestinationContent(destination)
                .onAppear { isProfileSheetVisible = true }
        }
        .task(id: isPresentingAppCover || showDownloads || yearRecap != nil ? nil : appState.pendingKinopoiskImport) {
            guard !isPresentingAppCover, !showDownloads, yearRecap == nil, let incoming = appState.pendingKinopoiskImport else { return }
            appState.pendingKinopoiskImport = nil
            mobileProfileMenuAnchor = nil
            kinopoiskHandoff = incoming
            profileDestination = .kinopoiskImport
        }
        #elseif os(tvOS)
        .environment(\.televisionProfileMenu, $televisionProfileMenu)
        .menuPresentation(item: $televisionProfileMenu, panel: .plain, onDismiss: openTelevisionProfileSelection) { anchor in
            televisionProfileMenuContent(anchor)
        }
        .fullScreenCover(item: $profileDestination) { destination in
            profileDestinationContent(destination)
        }
        #endif
        .task(id: automaticRecapIdentity) { await prepareYearRecap() }
        #if os(macOS)
        .disabled(yearRecap != nil)
        .accessibilityHidden(yearRecap != nil)
        .overlay {
            if let yearRecap { recapContent(yearRecap) }
        }
        #else
        .fullScreenCover(item: $yearRecap) { recapContent($0) }
        // The claim is released from the presentation state, not from the content's onDisappear:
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
        // Keyed on identity changes, not read per body, to keep the keychain read cheap. serverDidSwitch
        // is folded in so a same-user server change still re-reads.
        .task(id: profileCountIdentity) {
            refreshRememberedProfileCount()
        }
        .task(id: appState.serverDidSwitch) {
            // The shell survives server switches. Refresh the sources for the new session.
            let signal = appState.serverDidSwitch
            guard signal != lastProbedServerSwitch else { return }
            let isServerSwitch = lastProbedServerSwitch != -1
            let previousSignal = lastProbedServerSwitch
            lastProbedServerSwitch = signal
            // Release the latch on cancellation so the next appearance retries the probe.
            defer {
                if Task.isCancelled, lastProbedServerSwitch == signal {
                    lastProbedServerSwitch = previousSignal
                }
            }
            if isServerSwitch {
                let base = AppTab.baseTabs
                availableTabs = base
                liveTVServerIDs = []
                #if os(macOS)
                musicServerIDs = []
                #endif
                if let tab = selectedTab.appTab, !base.contains(tab) {
                    selectedTab = .home
                }
            }

            await probeOptionalTabs { signal == lastProbedServerSwitch }
        }
        // Adding a server (or another profile) authenticates through LoginView -> setAuthenticated, which changes the active server WITHOUT bumping serverDidSwitch, so the probe above never re-fires for the new backend. Re-probe here, else the previous server's Live TV / Music tabs linger and tapping a Live TV tab on a server without Live TV crashes.
        .onReceive(NotificationCenter.default.publisher(for: .loginDidComplete)) { _ in
            loginProbeTask?.cancel()
            loginProbeTask = Task { await recomputeOptionalTabsAfterLogin() }
        }
        // The server is back within a running session (upstream #122). Both probes below fail while it
        // is unreachable, so the launch decided "no Live TV, no Music" and the serverDidSwitch latch
        // meant it never asked again: the two tabs stayed gone until the app was force-quit. Answered
        // here rather than by loosening that latch, which guards a device-verified path.
        // upstream #81: the Downloads a profile sees are its own, so the store follows every switch.
        .task(id: appState.profileKey) {
            dependencies.activateDownloads()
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
        // Combining turned on, a server excluded, or a secondary moved to an address that answers (upstream #85).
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
            #if !os(tvOS)
            if requested == .downloads, !showDownloads, selectedTab != .downloads {
                PerformanceIntervals.shared.begin(.downloads)
            }
            #endif
            if tabsOnScreen.contains(.app(requested)) {
                selectedTab = .app(requested)
                return
            }
            #if os(iOS)
            if requested == .downloads { showDownloads = true }
            else if requested == .settings { profileDestination = .settings }
            #endif
        }
        #if os(iOS)
        .onChange(of: appState.pendingSharedTitle?.id) { _, _ in
            guard let request = appState.pendingSharedTitle, case .spotlight = request.destination,
                  dependencies.parentalGate.activeRequest == nil else { return }
            mobileProfileMenuAnchor = nil
            if showDownloads || isProfileSheetVisible {
                appState.spotlightWaitingForSheet = request.id
                showDownloads = false
                profileDestination = nil
            }
        }
        .onChange(of: appState.requestedLibraryDownloads, initial: true) { _, request in
            guard let request else { return }
            appState.requestedLibraryDownloads = nil
            PerformanceIntervals.shared.begin(.downloads)
            mobileProfileMenuAnchor = nil
            profileDestination = nil
            yearRecap = nil
            showDownloads = false
            libraryDownloadsRequest = request
            selectedTab = .app(.mediaLibrary)
        }
        #endif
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
            // Settings root (upstream #169). One update later, not in this one: rebuilding the page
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
        .onChange(of: selectedTab) { _, tab in
            if tab != .home { PerformanceIntervals.shared.finish(.coldHome, .cancelled) }
            if tab != .downloads && tab != .mediaLibrary && !showDownloads {
                PerformanceIntervals.shared.finish(.downloads, .cancelled)
            }
            #if os(iOS)
            mobileProfileMenuAnchor = nil
            #endif
            // The viewer moved, so the switch is over: a later tab change is theirs, not its.
            switchOrigin = nil
            // A profile forgotten on the profile tab changes no identity, so the count is re-read
            // on the way out, and the tab goes once only one profile is left.
            refreshRememberedProfileCount()
        }
        .onChange(of: appState.profileKey) { old, new in
            catalogDestination = nil
            #if os(iOS)
            mobileProfileMenuAnchor = nil
            libraryDownloadsRequest = nil
            #endif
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
    /// bar's selection on the old index (upstream #169). It re-reads its cards on appear anyway.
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
    /// The stale-tab drop is conditional, and that is the whole point of upstream #141: it costs the
    /// Settings tab its navigation stack (device-verified in upstream #62), so it is paid only where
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
    /// (upstream #122). The login probe now makes the same trade for the same reason whenever the
    /// server did not change (upstream #141); the server switch is the one site that still clears
    /// unconditionally, because there the tabs on screen belong to a backend that is gone.
    @MainActor
    private func recoverOptionalTabs() async {
        await probeOptionalTabs()
    }

    /// Refreshes the guide and the optional tabs supported by the platform. Publishes only for the
    /// active profile after all required probes finish.
    @MainActor
    private func probeOptionalTabs(isCurrent: @escaping () -> Bool = { true }) async {
        guard let userID = dependencies.activeUserID else { return }
        let profile = dependencies.activeProfileRef()
        let stillCurrent = { !Task.isCancelled && isCurrent() && dependencies.isActiveProfile(profile) }

        let liveIDs = await dependencies.liveTVServerIDs(activeUserID: userID, previouslyCapable: Set(liveTVServerIDs))
        guard stillCurrent() else { return }
        // Only the Mac renders MusicHomeView. Do not delay Live TV on mobile
        // while probing for a library the tab bar cannot display.
        #if !os(macOS)
        let hasMusic = false
        #else
        let musicIDs = await dependencies.musicServerIDs(activeUserID: userID, previouslyCapable: Set(musicServerIDs))
        guard stillCurrent() else { return }
        musicServerIDs = musicIDs
        let hasMusic = !musicIDs.isEmpty
        #endif

        liveTVServerIDs = liveIDs
        tabsProbedForServerID = appState.activeServer?.id
        if let tabs = OptionalTabPolicy.setToPublishAfterProbe(
            onScreen: availableTabs,
            hasMusic: hasMusic
        ) {
            availableTabs = tabs
        }
    }

    #if os(iOS) || os(tvOS)
    /// Identifies Settings as the Guardian-PIN presenter while it is up.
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
        // (upstream #126). Inside the tab content, never over the tab bar: the fix for the case that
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
            #if os(iOS)
            HomeView(showsLibrary: true, libraryDownloadsRequest: libraryDownloadsRequest)
            #elseif os(tvOS)
            HomeView(showsLibrary: true)
            #else
            EmptyView()
            #endif
        case .liveTV:
            // Selection is passed rather than inferred from onAppear: a tab that is not selected
            // keeps its content in the hierarchy, so its clocks have to be told (#96).
            // The full programme shelves push from Overview on tvOS too.
            ThemeNavigationStack {
                LiveTVTabView(isTabSelected: selectedTab == .liveTV, capableServerIDs: liveTVServerIDs)
                    .id(appState.profileKey)
            }
        case .catalog:
            #if os(iOS)
            CatalogView(destination: $catalogDestination, profileControls: profileControls())
            #else
            CatalogView(destination: $catalogDestination)
            #endif
        case .search:
            SearchView()
        case .music:
            #if os(macOS)
            MusicHomeView(capableServerIDs: musicServerIDs)
            #else
            EmptyView()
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

    #if os(iOS)
    static let profileChromeHeight = MobileTabProfileControls.diameter + 10

    private func profileControls() -> MobileTabProfileControls {
        MobileTabProfileControls(onOpenMenu: { anchor in
            mobileProfileMenuAnchor = anchor
        })
    }

    private var mobileProfileMenuOverlay: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topTrailing) {
                if let anchor = mobileProfileMenuAnchor {
                    Color.clear
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { mobileProfileMenuAnchor = nil }
                        .accessibilityHidden(true)
                        .transition(.identity)

                    mobileProfileMenu(at: anchor, in: geometry.frame(in: .global))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .animation(reduceMotion ? .easeOut(duration: 0.16) : .smooth(duration: 0.32),
                       value: mobileProfileMenuAnchor != nil)
        }
        .allowsHitTesting(mobileProfileMenuAnchor != nil)
    }

    private func mobileProfileMenu(at anchor: CGRect, in bounds: CGRect) -> some View {
        let inset: CGFloat = 10
        let width = min(265, max(1, bounds.width - 2 * inset))
        let trailing = min(max(inset, bounds.maxX - anchor.maxX), max(inset, bounds.width - width - inset))
        let top = max(inset, anchor.maxY - bounds.minY + 8)
        let entrance: AnyTransition = reduceMotion ? .opacity : .opacity
            .combined(with: .scale(scale: 0.92, anchor: .topTrailing))
            .combined(with: .offset(y: -8))

        // Present over the tab shell so the toolbar can update independently of the menu.
        return MobileProfileMenu(
            onOpen: { destination in
                mobileProfileMenuAnchor = nil
                openProfileDestination(destination)
            },
            onYearRecap: {
                mobileProfileMenuAnchor = nil
                openYearRecap()
            },
            onSwitchUser: { user in
                mobileProfileMenuAnchor = nil
                selectProfile(user)
            },
            availableHeight: max(0, bounds.height - top - inset)
        )
        .frame(width: width)
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mediaflow.profile.menu.panel")
        .accessibilityAction(.escape) { mobileProfileMenuAnchor = nil }
        .transition(.asymmetric(insertion: entrance, removal: .identity))
        .padding(.top, top)
        .padding(.trailing, trailing)
    }
    #endif

    #if os(iOS) || os(tvOS)
    @ViewBuilder
    private func profileDestinationContent(_ destination: MobileProfileDestination) -> some View {
        switch destination {
        #if os(iOS)
        case .kinopoiskImport:
            if let kinopoiskHandoff {
                ThemeNavigationStack {
                    KinopoiskImportView(handoff: kinopoiskHandoff)
                        .id(kinopoiskHandoff.id)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("common.done") { profileDestination = nil }.foregroundStyle(.primary)
                            }
                        }
                }
                .presentationSizing(.page)
            }
        #endif
        case .quickConnect:
            #if os(iOS)
            MobileQuickConnectSheet()
            #else
            TVQuickConnectAuthorizationView(onClose: { profileDestination = nil })
                .onExitCommand { profileDestination = nil }
                .themedPresentationBackground()
            #endif
        case .reviews:
            if let profile = dependencies.activeProfileRef() {
                let key = ProfileKey(serverID: profile.serverID, userID: profile.userID)
                let cached = dependencies.sessionRegistry.active.cachedActivityReviews(for: key)
                MobileReviewsFeedSheet(profile: profile, cachedReviews: cached)
            }
        case .settings, .account, .profiles, .statistics, .seerr:
            SettingsView(onClose: { profileDestination = nil }, initialMobilePage: settingsPage(for: destination))
                .id(settingsEpoch)
                .parentalGateHost(Self.settingsGateHost)
                .themedPresentationBackground()
            #if os(iOS)
                .presentationSizing(.page)
            #endif
        }
    }

    private func settingsPage(for destination: MobileProfileDestination) -> MobileSettingsPage? {
        switch destination {
        #if os(iOS)
        case .kinopoiskImport: .kinopoisk
        #endif
        case .account: .account
        case .profiles: .profiles
        case .statistics: .statistics
        case .seerr: .seerr
        case .settings, .quickConnect, .reviews: nil
        }
    }

    private func openYearRecap() {
        guard let identity = StatisticsIdentity(appState: appState, dependencies: dependencies) else { return }
        yearRecap = RecapPresentation(id: identity, report: nil)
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

    #if os(tvOS)
    private func televisionProfileMenuContent(_ anchor: TelevisionProfileMenuAnchor) -> some View {
        GeometryReader { geometry in
            let bounds = geometry.frame(in: .global)
            MobileProfileMenu(onOpen: { closeTelevisionProfileMenu(selecting: .destination($0)) },
                              onYearRecap: { closeTelevisionProfileMenu(selecting: .yearRecap) },
                              onSwitchUser: { closeTelevisionProfileMenu(selecting: .user($0)) })
                .glassEffect(.regular, in: .rect(cornerRadius: 28))
                .padding(.top, max(0, anchor.frame.maxY + 12 - bounds.minY))
                .padding(.trailing, max(0, bounds.maxX - anchor.frame.maxX))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        }
    }

    private func closeTelevisionProfileMenu(selecting selection: ProfileMenuSelection) {
        pendingProfileSelection = selection
        televisionProfileMenu = nil
    }

    private func openTelevisionProfileSelection() {
        guard let selection = pendingProfileSelection else { return }
        pendingProfileSelection = nil
        switch selection {
        case .destination(let destination): openProfileDestination(destination)
        case .yearRecap: openYearRecap()
        case .user(let user): selectProfile(user)
        }
    }
    #endif
}

#if os(tvOS)
private struct TelevisionProfileMenuAnchor: Identifiable {
    let frame: CGRect
    let id = UUID()
}

private extension EnvironmentValues {
    @Entry var televisionProfileMenu: Binding<TelevisionProfileMenuAnchor?>?
}

struct TVProfileButton: View {
    static let diameter: CGFloat = 62

    var topBarFocus: FocusState<TopBarFocus?>.Binding? = nil
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.shellProvidesProfileButton) private var shellProvidesProfileButton
    @Environment(\.televisionProfileMenu) private var televisionProfileMenu
    @State private var frame = CGRect.zero

    var body: some View {
        if !shellProvidesProfileButton, let user = appState.activeUser {
            if let topBarFocus {
                profileButton(for: user).focused(topBarFocus, equals: .profile)
            } else {
                profileButton(for: user)
            }
        }
    }

    private func profileButton(for user: JellyfinUser) -> some View {
        Button {
            televisionProfileMenu?.wrappedValue = TelevisionProfileMenuAnchor(frame: frame)
        } label: {
            ProfileAvatar(
                name: user.name,
                url: dependencies.activeProfileAvatarURL(userID: user.id, tag: user.primaryImageTag),
                diameter: 48,
                font: .system(size: 21, weight: .semibold),
                fill: AnyShapeStyle(Color.primary.opacity(0.12)),
                textStyle: AnyShapeStyle(.primary)
            )
            .frame(width: Self.diameter, height: Self.diameter)
            .foregroundStyle(.primary)
            .glassEffect(.regular, in: .circle)
        }
        .buttonStyle(GhostTileButtonStyle(cornerRadius: Self.diameter / 2))
        .contentShape([.interaction, .accessibility], Circle())
        .accessibilityLabel(Text("settings.profile.title"))
        .accessibilityValue(Text(verbatim: user.name))
        .accessibilityIdentifier("mediaflow.profile")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
    }
}
#endif

#if os(iOS) || os(tvOS)
enum MobileProfileDestination: String, Identifiable {
    case settings, account, profiles, quickConnect, statistics, reviews, seerr
    #if os(iOS)
    case kinopoiskImport
    #endif
    var id: Self { self }
}

#if os(tvOS)
private enum ProfileMenuSelection {
    case yearRecap
    case destination(MobileProfileDestination)
    case user(RememberedUser)
}
#endif

struct MobileProfileMenu: View {
    let onOpen: (MobileProfileDestination) -> Void
    let onYearRecap: () -> Void
    let onSwitchUser: (RememberedUser) -> Void
    #if os(iOS)
    var availableHeight: CGFloat? = nil
    #endif

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @State private var isExpanded = false
    #if os(tvOS)
    @ScaledMetric(relativeTo: .body) private var rowHeight = 68
    private let avatarDiameter: CGFloat = 46
    private let profileListMaxHeight: CGFloat = 345
    #else
    @ScaledMetric(relativeTo: .body) private var rowHeight = 44
    private let avatarDiameter: CGFloat = 31
    private var profileListMaxHeight: CGFloat {
        // The header, divider and management action remain visible above and below the list.
        min(280, max(CGFloat(rowHeight), (availableHeight ?? .infinity) - 2 * CGFloat(rowHeight) - 42))
    }
    #endif

    var body: some View {
        VStack(spacing: 3) {
            header
            if isExpanded {
                Divider().padding(.horizontal, 9).padding(.vertical, 4)
                profiles
                action("settings.mobile.profile.manage", symbol: "person.2", destination: .profiles)
            } else {
                #if os(iOS)
                ViewThatFits(in: .vertical) {
                    actions.fixedSize(horizontal: false, vertical: true)
                    ScrollView { actions }
                        .frame(height: availableHeight.map { max(rowHeight, $0 - rowHeight - 27) })
                }
                #else
                actions
                #endif
            }
        }
        .foregroundStyle(.primary)
        #if os(tvOS)
        .padding(14)
        .frame(width: 440)
        .onExitCommandIfEnabled(isExpanded) { collapseProfiles() }
        #else
        .padding(12)
        #endif
    }

    private var actions: some View {
        VStack(spacing: 3) {
            action("auth.quickConnect.title", symbol: "person.badge.key", destination: .quickConnect)
            action("reviews.feed.title", symbol: "text.bubble", destination: .reviews)
            action("settings.stats.title", symbol: "chart.bar.xaxis", destination: .statistics)
            row(onYearRecap) {
                Image(systemName: "film.stack").font(.body.weight(.medium)).frame(width: avatarDiameter)
                    .accessibilityHidden(true)
            } title: {
                Text("stats.recap.title")
            }
            .accessibilityIdentifier("mediaflow.profile.menu.yearRecap")
            action("tab.settings", symbol: "gearshape", destination: .settings)
        }
    }

    private var header: some View {
        menuButton {
            withAnimation(.snappy(duration: 0.25)) { isExpanded.toggle() }
        } label: {
            HStack(spacing: 11) {
                currentAvatar
                Text(verbatim: appState.activeUser?.name ?? String(localized: "settings.profile.title"))
                    .fontWeight(.semibold)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: isExpanded ? "chevron.down" : "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(minHeight: rowHeight)
            .padding(.horizontal, 9)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("mobile.profile.expand")
    }

    #if os(tvOS)
    private func collapseProfiles() {
        withAnimation(.snappy(duration: 0.25)) { isExpanded = false }
    }
    #endif

    @ViewBuilder
    private var profiles: some View {
        if let server = appState.activeServer {
            let users = dependencies.listRememberedUsers(serverID: server.id).filter { $0.id != appState.activeUser?.id }
            ScrollView {
                VStack(spacing: 3) {
                    row { onOpen(.account) } icon: {
                        currentAvatar
                    } title: {
                        Text("settings.mobile.profile.mine")
                    }
                    .accessibilityIdentifier("mediaflow.profile.menu.account")
                    ForEach(users) { user in
                        row { onSwitchUser(user) } icon: {
                            avatar(name: user.name, imageURL: dependencies.profileAvatarURL(
                                userID: user.id, tag: user.imageTag, baseURL: dependencies.preferredURL(for: server)
                            ))
                        } title: {
                            Text(verbatim: user.name).lineLimit(1)
                        }
                    }
                }
            }
            .frame(height: min(profileListMaxHeight, CGFloat(1 + users.count) * (rowHeight + 3)))
            .focusSectionCompat()
        }
    }

    private var currentAvatar: some View {
        let user = appState.activeUser
        return avatar(name: user?.name ?? "", imageURL: user.flatMap {
            dependencies.activeProfileAvatarURL(userID: $0.id, tag: $0.primaryImageTag)
        })
    }

    private func avatar(name: String, imageURL: URL?) -> some View {
        ProfileAvatar(name: name, url: imageURL, diameter: avatarDiameter, font: .subheadline.weight(.semibold),
                      fill: AnyShapeStyle(.gray), textStyle: AnyShapeStyle(.white))
            .accessibilityHidden(true)
    }

    private func action(_ title: LocalizedStringKey, symbol: String, destination: MobileProfileDestination) -> some View {
        row { onOpen(destination) } icon: {
            Image(systemName: symbol).font(.body.weight(.medium)).frame(width: avatarDiameter)
                .accessibilityHidden(true)
        } title: {
            Text(title)
        }
        .accessibilityIdentifier("mediaflow.profile.menu.\(destination.rawValue)")
    }

    private func row<Icon: View, Title: View>(_ action: @escaping () -> Void,
                                           @ViewBuilder icon: () -> Icon, @ViewBuilder title: () -> Title) -> some View {
        menuButton(action: action) {
            HStack(spacing: 11) {
                icon()
                title()
                Spacer(minLength: 0)
            }
            .frame(minHeight: rowHeight)
            .padding(.horizontal, 9)
            .contentShape(Rectangle())
        }
    }

    @ViewBuilder
    private func menuButton<Label: View>(action: @escaping () -> Void,
                                        @ViewBuilder label: () -> Label) -> some View {
        #if os(tvOS)
        Button(action: action, label: label)
            .buttonStyle(GhostTileButtonStyle(cornerRadius: 15))
        #else
        Button(action: action, label: label)
            .buttonStyle(.plain)
        #endif
    }
}
#endif

#if os(iOS)
struct MobileTabProfileControls: View {
    let onOpenMenu: (CGRect) -> Void
    var onOpenCatalogSearch: (() -> Void)? = nil

    private static let scale: CGFloat = 0.9
    static let diameter: CGFloat = 54 * scale
    static var usesToolbar: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        if Self.usesToolbar {
            buttons
        } else {
            buttons
                .padding(.trailing, LayoutMetrics.current(horizontalSizeClass).rowInset)
                .padding(.top, verticalSizeClass == .compact ? 10 : 6)
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            if let onOpenCatalogSearch { CatalogSearchButton(action: onOpenCatalogSearch) }
            profileButton
        }
    }

    private var profileButton: some View {
        GeometryReader { geometry in
            Button {
                onOpenMenu(geometry.frame(in: .global))
            } label: {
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
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("settings.profile.title"))
            .accessibilityIdentifier("mediaflow.profile")
        }
        .frame(width: Self.diameter, height: Self.diameter)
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
