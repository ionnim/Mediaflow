import SwiftUI

struct AppRouter: View {
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.scenePhase) private var scenePhase

    /// Guards the initial restore + splash against SwiftUI re-firing `.task` on AppRouter disappear (e.g. player modal on screen), which would otherwise re-show the splash.
    @State private var hasRestored = false
    @State private var homeLaunch = HomeLaunchPreparation()
    #if os(iOS) || os(tvOS)
    @State private var launchIntroFinished = false
    #endif
    /// Cloud data that landed while a restore was running. That restore may already have read an
    /// empty keychain, so it runs once more when it is done instead of the arrival being dropped.
    @State private var cloudDataArrivedDuringRestore = false
    /// Same `.task` re-fire guard for the server-switch handler: records the last serverDidSwitch value handled so a player dismissal doesn't re-run the probe + Seerr restore.
    @State private var lastHandledServerSwitch = 0

    /// Non-nil while the launch-time profile picker is armed. Picking a profile flips isAuthenticated=true which hides it.
    @State private var launchPickerServer: JellyfinServer?

    /// Profile chooser for the active server or a server with no resumable session.
    @State private var profileCover: ProfileCoverRequest?

    private struct ProfileCoverRequest: Identifiable {
        let server: JellyfinServer
        let context: LaunchProfilePickerView.Context
        var id: String { server.id }
    }

    /// One presentation for both library and Catalog links, including cold launches.
    @State private var deepLinkPresentation: DeepLinkPresentation?
    @State private var sharedTitleFailure: SharedTitleFailure?

    private struct SharedTitleLookup: Equatable {
        let id: UUID
        let profile: ProfileRef
        let sessionsRevision: UInt64
    }

    private enum SharedTitleFailure: String, Identifiable {
        case unavailable, originalLibrary, connection, catalog

        var id: String { rawValue }
        var message: LocalizedStringKey {
            switch self {
            case .unavailable: "share.title.unavailable"
            case .originalLibrary: "share.title.originalLibrary"
            case .connection: "share.title.connectionFailed"
            case .catalog: "catalog.empty.noServer.description"
            }
        }
    }

    /// Drives the WhatsNew fullScreenCover after the splash on a release-boundary launch; dismiss callback stamps the version seen.
    @State private var showWhatsNew = false
    @State private var didCheckWhatsNew = false

    /// Last requestContentReload this view answered. `.task(id:)` re-fires with the same id on every
    /// reappear, and re-running the session refresh on each modal dismissal would be pointless traffic.
    @State private var lastHandledContentReload = 0

    /// Both platforms: its change callback is an iOS concern, but the path STATUS it snapshots is
    /// what tells an unreachable server apart from a device with no network (upstream #122).
    @State private var pathObserver = NetworkPathObserver()

    #if !os(tvOS)
    /// Whether the fullscreen music player is up, and who may present it (the router only while
    /// nothing above it has claimed it).
    private var nowPlaying: NowPlayingPresentation {
        dependencies.musicPlaybackCoordinator.nowPlayingPresentation
    }

    /// (server, user) identity of the active session. Background music is scoped to it and must stop when it
    /// changes: server switch, same-server profile switch (switchToUser, which does NOT bump serverDidSwitch),
    /// active-server removal, logout (activeServer/activeUser -> nil), and tvOS-user change all land here.
    private var activeSessionIdentity: String {
        "\(appState.activeServer?.id ?? "none")|\(appState.activeUser?.id ?? "none")"
    }
    #endif

    /// A background launch (BGAppRefresh, a silent push) must not spend its budget on the foreground
    /// refresh; the real foreground runs it from `didBecomeActive`.
    private var launchIsInForeground: Bool {
        #if os(macOS)
        true
        #else
        UIApplication.shared.applicationState == .active
        #endif
    }

    private var launchPickerStillKnown: Bool {
        guard let server = launchPickerServer else { return true }
        return dependencies.listKnownServers().contains { $0.id == server.id }
    }

    /// Set by the first foreground run, so the launch run after the restore does not repeat it.
    @State private var didRunForegroundWork = false

    #if os(iOS) || os(tvOS)
    @State private var watchlistRequestImport: Task<Void, Never>?
    @State private var watchlistImportPolicy = WatchlistImportPolicy()
    #endif

    /// False while something is presented above the router and hosts the PIN cover itself: the
    /// profile picker here, or a `parentalGateHost()` surface such as the iOS Settings sheet.
    private var routerOwnsTheGate: Bool {
        profileCover == nil && dependencies.parentalGate.presenterStack.isEmpty
    }

    /// Keep a profile's request panel behind the profile picker or PIN entry.
    private var profileLocked: Bool {
        profileCover != nil || dependencies.parentalGate.activeRequest != nil
    }

    private var deferRequestPanel: Bool {
        #if os(iOS) || os(tvOS)
        if isShowingSplash || showWhatsNew { return true }
        #endif
        #if os(iOS) && DEBUG
        if HapticSceneRun.shared?.finished == false { return true }
        #endif
        return profileLocked || firstRun.defersNavigation
    }

    private struct FirstRunContext: Equatable {
        let profile: ProfileKey?
        let canPresent: Bool
    }

    private var authenticatedProfile: ProfileKey? {
        appState.isAuthenticated ? appState.profileKey : nil
    }

    private var launchAccessAvailable: Bool {
        !profileLocked && appState.pendingInvitation == nil && !appState.isLocalNetworkDenied
    }

    private var launchPresentationAvailable: Bool { !isShowingSplash && launchAccessAvailable }

    #if os(iOS)
    private var libraryDownloadsLink: DeepLinkRequest? {
        guard appState.isAuthenticated, !isShowingSplash, !profileLocked,
              appState.pendingInvitation == nil, !firstRun.defersNavigation else { return nil }
        return appState.pendingLibraryDownloadsLink
    }
    #endif

    private var sharedTitleLookup: SharedTitleLookup? {
        guard let request = appState.pendingSharedTitle, let profile = request.profile,
              launchAccessAvailable, appState.isAuthenticated, !firstRun.defersNavigation,
              !showWhatsNew, !appState.isMyRequestsPanelPresented,
              appState.activeServer?.id == profile.serverID, appState.activeUser?.id == profile.userID else { return nil }
        // A restored profile can verify its Spotlight credit while the intro plays.
        // Presentation, including any error alert, must still wait for the full intro.
        if isShowingSplash {
            #if !os(tvOS)
            guard case .spotlight(let route) = request.destination, route.kind == .person else { return nil }
            #else
            return nil
            #endif
        }
        #if !os(tvOS)
        guard !nowPlaying.isPresented else { return nil }
        #endif
        #if os(iOS)
        guard appState.spotlightWaitingForSheet != request.id else { return nil }
        #endif
        let registry = dependencies.sessionRegistry
        guard registry.active.server?.id == profile.serverID, registry.active.userID == profile.userID else { return nil }
        // On cold launch the Seerr session may arrive after the Jellyfin profile.
        if case .sharedTitle(let title) = request.destination, title.opensCatalog,
           dependencies.isRestoringSeerrForActiveProfile { return nil }
        return SharedTitleLookup(id: request.id, profile: profile, sessionsRevision: registry.participantsRevision)
    }

    private var firstRunContext: FirstRunContext {
        FirstRunContext(profile: authenticatedProfile, canPresent: launchPresentationAvailable)
    }

    private var firstRun: FirstRunOnboarding { dependencies.firstRunOnboarding }

    /// Leave startup, user-initiated navigation and the release notes in charge
    /// of the presentation host until the home screen is unobstructed.
    private var canLaunchYearRecap: Bool {
        guard didCheckWhatsNew, launchPresentationAvailable, !firstRun.defersNavigation,
              !showWhatsNew, !appState.isMyRequestsPanelPresented, !appState.requestProfilePicker,
              appState.pendingProfilePickerServerID == nil, !appState.requestContinueWatching,
              appState.pendingDeepLink == nil, !appState.isResolvingDeepLink,
              deepLinkPresentation == nil, sharedTitleFailure == nil,
              appState.requestedTab == nil, appState.rejectedProfileName == nil else { return false }
        #if !os(tvOS)
        if nowPlaying.isPresented { return false }
        #endif
        #if os(iOS) && DEBUG
        if HapticSceneRun.shared != nil { return false }
        #endif
        return true
    }

    /// Refresh the pending-approval count and, on iOS, keep the app-icon badge + notifications in sync.
    private func refreshPending() async {
        await AsyncSemaphore.Lane.$requestContext.withValue(.background) {
            #if os(iOS)
            await PendingRequestsSync.refreshAndSync(
                monitor: dependencies.pendingRequestsMonitor,
                preferences: dependencies.seerrNotificationPreferences,
                jellyfinServerID: dependencies.activeServer?.id,
                jellyfinUserID: dependencies.activeUserID,
                syncBadge: { await dependencies.syncAppIconBadge() }
            )
            #else
            await dependencies.pendingRequestsMonitor.refresh()
            #endif
        }
    }

    /// Who the Seerr connection belongs to, nil when there is none.
    private var seerrIdentityKey: String? {
        guard appState.isSeerrConnected else { return nil }
        return "\(appState.activeSeerrProfile?.serverID ?? ""):\(appState.activeSeerrProfile?.userID ?? ""):\(appState.activeSeerrUser?.id ?? 0)"
    }

    private var isShowingSplash: Bool {
        #if os(iOS) || os(tvOS)
        appState.isLoading || !launchIntroFinished
        #else
        appState.isLoading
        #endif
    }

    var body: some View {
        ZStack {
            Group {
                if appState.isAuthenticated {
                    authenticatedRoot
                        .environment(\.homeLaunchPreparation, preparesHome ? homeLaunch : nil)
                        .environment(\.performanceRootAvailable, launchPresentationAvailable
                                     && !showWhatsNew && !appState.isResolvingDeepLink && deepLinkPresentation == nil)
                } else {
                    Group {
                        if let server = launchPickerServer {
                            LaunchProfilePickerView(server: server)
                        } else {
                            ServerDiscoveryView()
                        }
                    }
                    .themedRootBackground()
                    #if os(iOS)
                    .environment(\.colorScheme, .dark)
                    #endif
                }
            }
            #if os(tvOS)
            .disabled(isShowingSplash)
            .accessibilityHidden(isShowingSplash)
            #endif

            // Let the launch animation finish while the destination loads beneath it.
            if isShowingSplash {
                #if os(iOS) || os(tvOS)
                SplashView(onPlaybackFinished: { launchIntroFinished = true })
                    .transition(SplashView.launchTransition)
                    .zIndex(1)
                #else
                SplashView(showIntro: firstRun.awaitsFirstProfile)
                    .transition(SplashView.launchTransition)
                #endif
            }

            // Masks the stale detail view (~1-2s) between deep-link player dismiss and the new fullScreenCover sliding in.
            if appState.isResolvingDeepLink && !firstRun.defersNavigation {
                pageBackground
                    .ignoresSafeArea()
                    .transition(.opacity)
                    #if os(iOS) || os(tvOS)
                    .zIndex(2)
                    #endif
            }

            // Topmost, splash included: with Local Network access off, every screen underneath is
            // showing a wrong reason for the same one cause (upstream #92). Raised only once nothing
            // in the app is getting through, so a session another route is serving stays uncovered.
            #if os(iOS)
            if appState.isLocalNetworkDenied {
                LocalNetworkDeniedView {
                    await recheckLocalNetworkAccess()
                }
                .transition(.opacity)
                .zIndex(3)
            }
            #endif
        }
        #if os(iOS) || os(tvOS)
        .animation(.easeInOut(duration: 0.55), value: isShowingSplash)
        #else
        .animation(.easeOut(duration: 0.4), value: isShowingSplash)
        #endif
        .animation(.easeInOut(duration: 0.2), value: appState.isResolvingDeepLink)
        .animation(.easeInOut(duration: 0.2), value: appState.isLocalNetworkDenied)
        // Keyed on who is connected, not on the flag: a switch between two Seerr profiles keeps the flag true.
        // A task would restart whenever the router reappears under the player.
        .onChange(of: seerrIdentityKey, initial: true) { _, identity in
            if identity != nil, appState.isSeerrConnected {
                Task { await refreshPending() }
            } else {
                dependencies.pendingRequestsMonitor.reset()
            }
        }
        .myRequestsPresentation(profileLocked: deferRequestPanel)
        #if os(iOS) && DEBUG
        .overlay {
            if let run = HapticSceneRun.shared, launchPresentationAvailable, scenePhase == .active,
               !showWhatsNew, !firstRun.defersNavigation, !appState.isMyRequestsPanelPresented,
               appState.pendingDeepLink == nil, deepLinkPresentation == nil, !nowPlaying.isPresented {
                if let profile = authenticatedProfile {
                    HapticSceneLaunch(run: run, profile: profile)
                        .allowsHitTesting(false)
                } else {
                    Color.clear.allowsHitTesting(false).onAppear {
                        if !run.finished { run.note("waitingForProfile") }
                    }
                }
            }
        }
        #endif
        #if os(iOS) || os(tvOS)
        .onChange(of: dependencies.watchlistRequestAccount, initial: true) { _, account in
            dependencies.myRequestsWatcher.premieres.reset()
            refreshWatchlistRequests(for: account)
        }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: .seerrPendingRequestsShouldRefresh)) { _ in
            Task { await refreshPending() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .seerrRequestsDidChange)) { _ in
            #if os(iOS) || os(tvOS)
            refreshWatchlistRequests(for: dependencies.watchlistRequestAccount, checkPremieres: false)
            #endif
            Task { await refreshPending() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .cloudSyncDidApplyChanges)) { _ in
            // Fresh install: the initial restore finishes on an empty keychain and
            // routes to discovery before the first cloud-sync fetch lands. Re-run
            // the restore when synced data arrives so the profile picker appears
            // without an app relaunch.
            guard CloudArrivalRestorePolicy.shouldRerunRestore(
                isAuthenticated: appState.isAuthenticated, launchPickerShown: launchPickerServer != nil,
                launchPickerServerStillKnown: launchPickerStillKnown,
                hasKnownServers: true)
            else { return }
            guard !appState.isLoading else {
                cloudDataArrivedDuringRestore = true
                return
            }
            Task { await restoreSession() }
        }
        // The lifecycle runs off UIApplication's notifications, not scenePhase: a player (or any UIKit
        // fullScreen modal) over the router makes it disappear, and a disappeared view gets no
        // .task(id: scenePhase) or .onChange(of: scenePhase) at all, while .onReceive still fires.
        #if os(macOS)
        .task(id: scenePhase) { handleLifecycle(scenePhase) }
        #else
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            handleLifecycle(.background)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            handleLifecycle(.active)
        }
        #endif
        .task {
            guard !hasRestored else { return }
            hasRestored = true
            await restoreSession()
            if Task.isCancelled || !appState.isAuthenticated || firstRun.awaitsFirstProfile {
                PerformanceIntervals.shared.finish(.coldHome, .cancelled)
            }
            if !didRunForegroundWork, launchIsInForeground { runForegroundWork() }
        }
        .task {
            // The change callback re-resolves the route on a Wi-Fi handoff, which a phone or a Mac
            // has and an Apple TV does not, and takes back what the old network proved (audit
            // NET-201). The monitor itself runs everywhere: NetworkPathSnapshot is what tells an
            // unreachable server apart from a device with no network at all (upstream #122).
            #if os(iOS) || os(macOS)
            pathObserver.onPathChange = { dependencies.networkPathDidSettle() }
            #endif
            pathObserver.start()
        }
        // The server is back within a running session, so re-learn what the launch could not
        // (upstream #122). Home has its own observer for its rows, TabRootView for its optional
        // tabs; these two are the rest, and without them the recovered session kept a blank profile
        // picture and a Seerr that claimed it was never set up until the app was force-quit.
        .task(id: appState.requestContentReload) {
            let signal = appState.requestContentReload
            guard signal > 0, signal != lastHandledContentReload else { return }
            lastHandledContentReload = signal
            defer {
                if Task.isCancelled, lastHandledContentReload == signal {
                    lastHandledContentReload = 0
                }
            }
            await refreshSessionAfterOutage()
        }
        .task(id: firstRun.defersNavigation ? nil : appState.pendingItemLink?.id) {
            guard !firstRun.defersNavigation else { return }
            await resolvePendingDeepLink()
        }
        .task(id: sharedTitleLookup) {
            guard let lookup = sharedTitleLookup else { return }
            await resolveSharedTitle(lookup)
        }
        #if os(iOS)
        .task(id: libraryDownloadsLink?.id) {
            guard let request = libraryDownloadsLink else { return }
            showWhatsNew = false
            deepLinkPresentation = nil
            appState.isMyRequestsPanelPresented = false
            nowPlaying.dismiss()
            if profileCover != nil {
                profileCover = nil
                if dependencies.parentalGate.activeRequest != nil { dependencies.parentalGate.resolve(false) }
            }
            appState.requestedLibraryDownloads = request.id
            appState.completeDeepLink(request.id)
        }
        #endif
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let request = appState.pendingSharedTitle, launchPresentationAvailable,
               !appState.isAuthenticated || sharedTitleLookup != nil {
                HStack(spacing: 12) {
                    if appState.isAuthenticated {
                        ProgressView().accessibilityHidden(true)
                        Text("share.title.opening")
                    } else {
                        Text("share.title.signIn")
                    }
                    Button("common.cancel") { appState.completeDeepLink(request.id) }
                }
                .padding(12)
                .glassEffect(in: .capsule)
                .padding()
            }
        }
        .task(id: appState.requestContinueWatching && !firstRun.defersNavigation) {
            guard !firstRun.defersNavigation else { return }
            await resolveContinueWatchingRequest()
        }
        // A switch to a server this device holds no resumable session for (upstream #74). Nothing was
        // switched, so the current session stands: offer that server's profiles (and the sign-in behind
        // "Add another profile") and let the pick do the switching.
        .task(id: appState.pendingProfilePickerServerID) {
            guard let serverID = appState.pendingProfilePickerServerID else { return }
            appState.pendingProfilePickerServerID = nil
            guard let server = dependencies.listKnownServers().first(where: { $0.id == serverID }) else { return }
            if appState.isAuthenticated {
                profileCover = ProfileCoverRequest(server: server, context: .switchServer)
            } else {
                // Already on the launch picker: re-point it rather than stack a cover on top of it.
                // Also what stops that picker from lingering on the previous server after a switch out
                // of its own server sheet.
                launchPickerServer = server
            }
        }
        .task(id: appState.serverDidSwitch) {
            guard appState.serverDidSwitch > 0 else { return }
            guard appState.serverDidSwitch != lastHandledServerSwitch else { return }
            let handledSignal = appState.serverDidSwitch
            lastHandledServerSwitch = handledSignal
            // Latch rollback on cancellation (player cover presenting mid-probe cancels AFTER the latch); else the reappear re-fire is guarded away and the switch is left half-applied.
            defer {
                if Task.isCancelled, lastHandledServerSwitch == handledSignal {
                    lastHandledServerSwitch = handledSignal - 1
                }
            }
            // Capture the probe target ONCE: re-reading activeServer after the await could observe a NEWER switch's pointer and authenticate a mixed identity.
            let probedServer = dependencies.activeServer
            let profileSpan = PerformanceIntervals.shared.pendingSwitch(to: probedServer?.id)
            defer { if Task.isCancelled { profileSpan?.finish(.cancelled) } }
            do {
                let user = try await dependencies.probeActiveUser()
                // Superseded mid-probe (newer switch re-keyed the task): stale result must not touch AppState/Seerr.
                guard !Task.isCancelled else { return }
                if let user, let server = probedServer {
                    appState.setAuthenticated(server: server, user: user)
                    // The probe carries the server's own name; re-stamp the caches so the switched-to identity is right on the next cold launch too.
                    dependencies.persistActiveUserName(user.name, userID: user.id, serverID: server.id)
                    // Restore the per-(server,user) Seerr session so Catalog reflects the new identity.
                    await dependencies.applySeerrSession(
                        forJellyfinUserID: user.id,
                        jellyfinServerID: server.id
                    )
                    guard !Task.isCancelled else { return }
                    // Last, because it delays nothing the user is waiting for: the profiles of the
                    // server just switched to are a cache nobody has re-read since it was last
                    // active (upstream #90).
                    let reconcile = await dependencies.reconcileRememberedProfiles()
                    // The pass can end the session it rode on (the profile was deleted on the
                    // server between the probe above and this request). Route it here rather than
                    // through requestSessionReroute, whose bump would re-key this very task.
                    if reconcile.endedActiveSession, !Task.isCancelled {
                        launchPickerServer = dependencies.activeServer
                        appState.isAuthenticated = false
                    }
                } else {
                    profileSpan?.finish(.failed)
                    // Token expired, no remembered user, or the active server was removed with no
                    // successor: route to the picker for the new active server, or fall through to
                    // ServerDiscoveryView when there is none. Assign unconditionally so a nil
                    // activeServer clears any stale picker instead of stranding a deleted server.
                    launchPickerServer = dependencies.activeServer
                    appState.isAuthenticated = false
                }
            } catch {
                // Cancellation is never a verdict on the target server: a superseded switch cancels this task and URLSession throws, which we must not misread as a transport failure and roll back the user's NEWER pick.
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                profileSpan?.finish(.failed)
                // Avoid rollback loops: if appState already holds the active server (just rolled back, probe still failing), let the failure stand for the next user action to surface.
                if let previous = appState.activeServer,
                   previous.id != dependencies.activeServer?.id {
                    try? dependencies.rollbackSwitch(to: previous.id)
                }
            }
        }
        // The same cover every other detail page opens in, so a deep-linked page closes from the same
        // corner, hides its close while a page is pushed, and can host the music player (upstream #142).
        .detailCoverModal(item: $deepLinkPresentation) { presentation in
            if presentation.isAvailable {
                switch presentation {
                case .library(let item, let autoPlay, _):
                    DetailRouterView(item: item, autoPlay: autoPlay)
                case .catalog(let media, _):
                    CatalogDetailView(media: media)
                }
            }
        }
        .onChange(of: deepLinkPresentation?.isAvailable ?? true) { _, available in
            if !available { deepLinkPresentation = nil }
        }
        .alert(item: $sharedTitleFailure) { failure in
            Alert(title: Text("share.title.failed"), message: Text(failure.message),
                  dismissButton: .default(Text("common.ok")))
        }
        #if !os(tvOS)
        // The router's own player cover, for a track started where nothing is presented above it
        // (the Music tab's card and track list). A surface that IS presented above it hosts its own
        // via `nowPlayingCoverHost()`, because a cover cannot stack on a cover from the same hosting
        // controller, and BOTH shells are one such controller (upstream #140, re-measured in #110
        // round 3: the top bar is no exception).
        .fullScreenCoverCompat(isPresented: Binding(
            get: { nowPlaying.isPresented && nowPlaying.routerPresents },
            set: { if !$0 { nowPlaying.dismiss() } }
        )) {
            NowPlayingView(onClose: { nowPlaying.dismiss() })
        }
        // Background music is scoped to the active (server, user) session; stop it whenever that identity
        // changes (server switch, profile switch, active-server removal, logout). No-op when nothing is playing.
        .onChange(of: activeSessionIdentity) { _, _ in
            if dependencies.musicPlaybackCoordinator.currentItem != nil {
                dependencies.musicPlaybackCoordinator.stop()
            }
        }
        #endif
        .fullScreenCoverCompat(isPresented: $showWhatsNew) {
            if let entry = Changelog.latest {
                WhatsNewView(entry: entry) {
                    ChangelogPreferences.markCurrentSeen()
                    showWhatsNew = false
                }
                .themedPresentationBackground()
            }
        }
        // The router hosts the PIN cover for everything that lives at its own level. A surface
        // presented above it (the iOS Settings sheet) registers with the gate and hosts its own,
        // because a cover cannot stack on a sheet from the same hosting controller.
        .fullScreenCoverCompat(item: Binding(
            get: { routerOwnsTheGate ? dependencies.parentalGate.activeRequest : nil },
            set: { if $0 == nil { dependencies.parentalGate.resolve(false) } }
        )) { request in
            PINEntryView(mode: .unlock(reason: request.reason)) { unlocked in
                dependencies.parentalGate.resolve(unlocked)
            }
        }
        .fullScreenCoverCompat(item: $profileCover) { cover in
            LaunchProfilePickerView(
                server: cover.server,
                context: cover.context,
                onFinished: { profileCover = nil }
            )
            .themedPresentationBackground()
            // The AppRouter-level PIN cover can't stack on this cover (one cover per host view),
            // so the gate presents from inside while this one is up.
            .fullScreenCoverCompat(item: Binding(
                get: { dependencies.parentalGate.activeRequest },
                set: { if $0 == nil { dependencies.parentalGate.resolve(false) } }
            )) { request in
                PINEntryView(mode: .unlock(reason: request.reason)) { unlocked in
                    dependencies.parentalGate.resolve(unlocked)
                }
            }
        }
        // The profile badge opens the chooser when its presentation host is available.
        .onChange(of: appState.requestProfilePicker) { _, requested in
            guard requested else { return }
            appState.requestProfilePicker = false
            guard profileCover == nil, deepLinkPresentation == nil, !showWhatsNew, !firstRun.defersNavigation,
                  let server = appState.activeServer else { return }
            #if !os(tvOS)
            guard !nowPlaying.isPresented else { return }
            #endif
            profileCover = ProfileCoverRequest(server: server, context: .chooser)
        }
        .onChange(of: isShowingSplash) { _, isShowingSplash in
            guard !isShowingSplash else { return }
            LogTap.shared.note("[launch] splash dismissed")
        }
        .onChange(of: firstRunContext, initial: true) { _, context in
            firstRun.update(profile: context.profile, canPresent: context.canPresent)
        }
        .onChange(of: launchPresentationAvailable, initial: true) { _, available in
            guard available, !didCheckWhatsNew else { return }
            didCheckWhatsNew = true
            #if os(iOS) && DEBUG
            if HapticSceneRun.shared != nil { return }
            #endif
            if firstRun.defersNavigation {
                ChangelogPreferences.markCurrentSeen()
                return
            }
            if ChangelogPreferences.shouldShowOnLaunch(isExistingUser: appState.isAuthenticated) {
                #if os(iOS)
                showWhatsNew = appState.pendingSharedTitle == nil && appState.pendingLibraryDownloadsLink == nil
                #else
                showWhatsNew = appState.pendingSharedTitle == nil
                #endif
            } else {
                ChangelogPreferences.bootstrapIfNeeded()
            }
        }
    }

    @ViewBuilder
    private var authenticatedRoot: some View {
        if let profile = authenticatedProfile, firstRun.presentedProfile == profile {
            let settings = dependencies.profileSettings.settings(for: profile)
            FirstRunOnboardingView(settings: settings) { draft in
                let ref = ProfileRef(serverID: profile.serverID, userID: profile.userID)
                guard launchPresentationAvailable, dependencies.isActiveProfile(ref) else { return }
                firstRun.finish(for: profile, activeProfile: authenticatedProfile) {
                    draft?.apply(to: settings) { dependencies.themeSongPlayer.evaluate() }
                }
            }
            .id(profile)
            .disabled(!launchPresentationAvailable)
            .accessibilityHidden(!launchPresentationAvailable)
        } else if firstRun.awaitsFirstProfile {
            // Hold the root while the splash, profile picker or PIN still owns the screen.
            pageBackground.ignoresSafeArea()
        } else {
            #if os(iOS)
            TabRootView(canLaunchYearRecap: canLaunchYearRecap,
                        isPresentingAppCover: isShowingSplash || appState.isResolvingDeepLink
                        || showWhatsNew || profileCover != nil || deepLinkPresentation != nil || nowPlaying.isPresented)
            #else
            TabRootView(canLaunchYearRecap: canLaunchYearRecap)
            #endif
        }
    }

    /// Feeds the active user's first Resume item through the deep-link channel. Triggered by ContinueWatchingIntent; the intent stays trivial to respect tvOS-Siri's "no async work" voice-invocation policy.
    private func resolveContinueWatchingRequest() async {
        guard appState.requestContinueWatching else { return }

        // Cold-launch wait (Siri may hand control before restoreSession finishes), 8s cap so a fresh install / picker doesn't poll for the process lifetime and pop a sheet minutes later.
        let waitDeadline = Date().addingTimeInterval(8)
        while !appState.isAuthenticated, !Task.isCancelled, Date() < waitDeadline {
            try? await Task.sleep(for: .milliseconds(150))
        }
        // Cancelled (re-keyed/disappeared): leave the signal armed so the restarted task still acts on it.
        guard !Task.isCancelled else { return }
        guard appState.isAuthenticated, let user = appState.activeUser else {
            appState.requestContinueWatching = false
            return
        }

        let response = try? await dependencies.jellyfinLibraryService.getResumeItems(
            userID: user.id,
            mediaType: "Video",
            limit: 1
        )
        guard !Task.isCancelled else { return }
        appState.requestContinueWatching = false
        if let item = response?.items.first {
            appState.openDeepLink(.item(DeepLinkRoute(itemID: item.id, autoPlay: false)))
        }
    }

    /// Re-asks the system about the address the standing Local Network denial was measured on, and
    /// takes the overlay down if it is gone. Runs when the app comes forward, because returning from
    /// Settings is exactly how the answer changes, and from the overlay's own retry button.
    ///
    /// Clearing the flag is not enough on its own: the screens behind it gave up while the
    /// permission was off and would still be showing that failure, so this also asks them to reload.
    #if os(iOS)
    private func recheckLocalNetworkAccess() async {
        guard appState.isLocalNetworkDenied else { return }
        let denied = await LocalNetworkAccess.stillDenied()
        guard !denied else { return }
        appState.isLocalNetworkDenied = false
        appState.requestContentReload &+= 1
    }
    #endif

    /// Top Shelf and internal item links retain their short restore window and playback intent.
    private func resolvePendingDeepLink() async {
        guard let request = appState.pendingItemLink, case .item(let route) = request.destination else { return }
        // Cold-launch race: URL arrives before restoreSession finishes. Wait, 8s cap, since a missing-token state can leave isAuthenticated false at the picker and an unbounded wait would lock the user behind our overlay.
        let waitDeadline = Date().addingTimeInterval(8)
        while !appState.isAuthenticated, !Task.isCancelled, Date() < waitDeadline {
            try? await Task.sleep(for: .milliseconds(150))
        }
        // Cancelled (re-keyed/disappeared): don't consume the pending id; the restarted task picks it up with full time.
        guard !Task.isCancelled, appState.pendingItemLink?.id == request.id else { return }
        guard appState.isAuthenticated, let user = appState.activeUser else {
            appState.completeDeepLink(request.id)
            return
        }
        if appState.isMyRequestsPanelPresented {
            // Same host: the detail cover cannot land until the panel's own dismissal has finished.
            appState.isMyRequestsPanelPresented = false
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, appState.pendingItemLink?.id == request.id else { return }
        }
        // Dismiss any active player before the new sheet (TopShelf often fires over a backgrounded paused player, else its modal stays on top of the new cover). Two-step: (1) bump requestPlayerDismissal so detail views flip showPlayer (keeps the binding path consistent on return); (2) walk the modal chain to dismiss PlayerHostController directly, since binding-driven dismiss proved unreliable across scene-foreground.
        // A deep link is deliberate navigation: drop a server-switch cover (abandon the pending
        // switch) and cancel any PIN challenge started from it, else its continuation later runs a
        // stale switch.
        if profileCover != nil {
            profileCover = nil
            if dependencies.parentalGate.activeRequest != nil {
                dependencies.parentalGate.resolve(false)
            }
        }
        appState.requestPlayerDismissal &+= 1
        PlayerModalDismisser.dismissActive(logPrefix: "[AppRouter]")
        // Let UIKit finish the dismiss before the new fullScreenCover, else it races and SwiftUI warns "presenting from a VC that is being dismissed" or the modal never lands.
        try? await Task.sleep(for: .milliseconds(250))

        guard !Task.isCancelled, appState.pendingItemLink?.id == request.id else { return }
        let item = await fetchDeepLinkItem(id: route.itemID, serverID: route.serverID, activeUserID: user.id)
        guard !Task.isCancelled, appState.pendingItemLink?.id == request.id else { return }
        deepLinkPresentation = item.map {
            .library($0, autoPlay: route.autoPlay)
        }
        // Keep the mask through the cover's slide-in.
        try? await Task.sleep(for: .milliseconds(300))
        if !Task.isCancelled { appState.completeDeepLink(request.id) }
    }

    private func resolveSharedTitle(_ lookup: SharedTitleLookup) async {
        guard !Task.isCancelled, let request = appState.pendingSharedTitle,
              request.id == lookup.id, sharedTitleLookup == lookup else { return }
        sharedTitleFailure = nil

        do {
            let replacingCover = deepLinkPresentation != nil
            if replacingCover {
                deepLinkPresentation = nil
            }
            #if !os(tvOS)
            if case .spotlight(let route) = request.destination {
                // Overlap dismissal with server validation. Keep the result local to
                // this task so cancellation or a profile switch cannot reuse a credit.
                let readyAt = ContinuousClock.now.advanced(by: .milliseconds(350))
                let result: Result<SharedTitleResolver.Match?, Error>
                do {
                    result = .success(try await dependencies.resolveSpotlight(route, for: lookup.profile))
                } catch {
                    result = .failure(error)
                }
                if replacingCover { try await Task.sleep(until: readyAt, clock: .continuous) }
                while isShowingSplash, sharedTitleLookup == lookup {
                    try await Task.sleep(for: .milliseconds(80))
                }
                guard !Task.isCancelled, launchPresentationAvailable, sharedTitleLookup == lookup else { return }
                let match = try result.get()
                if let match, match.isCurrent() {
                    deepLinkPresentation = .library(match.item, autoPlay: false, isCurrent: match.isCurrent)
                } else {
                    sharedTitleFailure = .unavailable
                }
                appState.completeDeepLink(lookup.id)
                return
            }
            #endif
            if replacingCover { try await Task.sleep(for: .milliseconds(350)) }
            guard sharedTitleLookup == lookup, case .sharedTitle(let title) = request.destination else { return }
            if let media = title.catalogMedia, appState.isSeerrConnected,
               appState.activeSeerrProfile == lookup.profile {
                let profile = lookup.profile
                deepLinkPresentation = .catalog(media) { [appState] in
                    appState.activeServer?.id == profile.serverID && appState.activeUser?.id == profile.userID
                        && appState.activeSeerrProfile == profile && appState.isSeerrConnected
                }
                appState.completeDeepLink(lookup.id)
                return
            }
            // A profile without Seerr can still open a released title in its own library.
            let sources = dependencies.sharedTitleSources(for: lookup.profile)
            let match = try await SharedTitleResolver.resolve(title, sources: sources)
            guard !Task.isCancelled, sharedTitleLookup == lookup else { return }
            if let match, match.isCurrent() {
                deepLinkPresentation = .library(match.item, autoPlay: false, isCurrent: match.isCurrent)
            } else if title.opensCatalog {
                sharedTitleFailure = .catalog
            } else {
                sharedTitleFailure = title.providers.isEmpty ? .originalLibrary : .unavailable
            }
        } catch is CancellationError {
            guard !Task.isCancelled, sharedTitleLookup == lookup else { return }
            sharedTitleFailure = .unavailable
        } catch SharedTitleResolver.Failure.signInRequired {
            guard !Task.isCancelled, sharedTitleLookup == lookup else { return }
            // Use the ordinary expired-session path. The title stays queued at the profile picker.
            await refreshActiveUserIdentity(expectedUserID: lookup.profile.userID)
            guard !Task.isCancelled, sharedTitleLookup == lookup else { return }
            sharedTitleFailure = .connection
        } catch {
            guard !Task.isCancelled, sharedTitleLookup == lookup else { return }
            sharedTitleFailure = .connection
        }
        appState.completeDeepLink(lookup.id)
    }

    /// An item from another server of a combined shelf is asked of that server and keeps its id, so
    /// the detail page plays it and reports progress there (upstream #218). A server that is no
    /// longer a secondary is either the active one by now, which then answers, or one Combine left
    /// since the shelf drew it, which the active server knows nothing of: that link opens nothing,
    /// as one to an item deleted since does.
    private func fetchDeepLinkItem(id: String, serverID: String?, activeUserID: String) async -> JellyfinItem? {
        let registry = dependencies.sessionRegistry
        guard let serverID, let session = registry.secondary(serverID: serverID) else {
            if let serverID, serverID != registry.active.server?.id {
                LogTap.shared.note("[deeplink] server \(serverID.prefix(8)) is not combined any more, asking the active one")
            }
            return try? await dependencies.jellyfinItemService.getItemDetail(userID: activeUserID, itemID: id)
        }
        var item = try? await session.itemService.getItemDetail(userID: session.userID, itemID: id)
        if item != nil, item?.serverID == nil { item?.serverID = serverID }
        return item
    }

    private func handleLifecycle(_ phase: ScenePhase) {
        if phase == .background {
            #if os(tvOS)
            TopShelfRefresher.refreshBeforeSuspension()
            #elseif os(iOS)
            // Queue the next background poll when leaving the foreground, only while opted in.
            if dependencies.seerrNotificationPreferences.notifyPendingRequests {
                PendingRequestsBackgroundRefresh.schedule()
            }
            #endif
        }
        guard phase == .active else { return }
        runForegroundWork()
    }

    /// What a return to the front refreshes: the Catalog badge, CloudKit, the live-stream sweep and
    /// (iOS) the route. It runs off the UIApplication notification like the rest of `handleLifecycle`.
    /// A `.task(id: scenePhase)` re-ran all of it on every player dismissal and stayed silent for a
    /// foreground with the player up (SHELL-204).
    private func runForegroundWork() {
        #if os(iOS) || os(tvOS)
        if didRunForegroundWork {
            refreshWatchlistRequests(for: dependencies.watchlistRequestAccount, foreground: true)
        }
        #endif
        didRunForegroundWork = true
        Task { @MainActor in
            #if os(iOS)
            await recheckLocalNetworkAccess()
            #endif
            await refreshPending()
            await sweepOrphanedLiveStreams()
            await dependencies.cloudSync?.fetchNow()
            #if os(iOS)
            dependencies.scheduleRouteResolve()
            #endif
        }
    }

    #if os(iOS) || os(tvOS)
    private func refreshWatchlistRequests(for account: WatchlistRequestAccount?, foreground: Bool = false,
                                          checkPremieres: Bool = true) {
        guard watchlistImportPolicy.begin(account, foreground: foreground) else { return }
        watchlistRequestImport?.cancel()
        watchlistRequestImport = account.map { account in
            Task(priority: .utility) {
                await AsyncSemaphore.Lane.$requestContext.withValue(.background) {
                    var series = Set<Int>()
                    let success = await dependencies.refreshWatchlistRequests(for: account, requestedSeries: &series)
                    guard !Task.isCancelled else { return }
                    watchlistImportPolicy.finish(success: success)
                    if checkPremieres {
                        await dependencies.refreshSeasonPremieres(for: account, requested: series)
                    }
                }
            }
        }
    }
    #endif

    private var preparesHome: Bool {
        appState.isLoading && appState.isAuthenticated && launchAccessAvailable
            && !firstRun.defersNavigation && !firstRun.awaitsFirstProfile && appState.requestedTab == nil
            && !appState.isResolvingDeepLink && appState.pendingSharedTitle == nil
    }

    private func restoreSession() async {
        appState.isLoading = true
        let splashStart = ContinuousClock.now

        // Fresh install: give the first iCloud fetch a bounded head start so a
        // synced household lands on the profile picker instead of discovery.
        if dependencies.listKnownServers().isEmpty,
           dependencies.cloudSync?.isEnabled == true {
            appState.isCloudSyncProbing = true
            await dependencies.cloudSync?.waitForInitialSync(timeout: 6)
            appState.isCloudSyncProbing = false
        }

        await performRestore()

        // upstream #147: a live session that ended with the Apple TV rather than with a Back press
        // left a tuner open on the server, and this is the first moment a session exists to close it
        // with. Detached: it is a repair of the last run, not something the splash should wait on.
        Task { await sweepOrphanedLiveStreams() }

        let minimum = SplashView.minimumDisplayDuration(awaitsFirstProfile: firstRun.awaitsFirstProfile)
        let remaining = minimum - splashStart.duration(to: .now)
        if remaining > .zero {
            try? await Task.sleep(for: remaining)
        }
        // The extra budget starts at the end of the minimum intro, not after a slow restore.
        // A missing Home, a locked profile or a deep link must never hold up navigation.
        let deadline = splashStart.advanced(by: minimum + .milliseconds(1_500))
        while preparesHome, homeLaunch.needsTime(for: authenticatedProfile),
              ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(40))
        }
        appState.isLoading = false

        if cloudDataArrivedDuringRestore {
            cloudDataArrivedDuringRestore = false
            if CloudArrivalRestorePolicy.shouldRerunRestore(
                isAuthenticated: appState.isAuthenticated, launchPickerShown: launchPickerServer != nil,
                launchPickerServerStillKnown: launchPickerStillKnown,
                hasKnownServers: !dependencies.listKnownServers().isEmpty) {
                await restoreSession()
            }
        }
    }

    /// Close live streams an earlier run left open on the server (#147). Cheap when there is nothing
    /// to do: the ledger is a local read, and a run with no leftovers makes no request at all.
    private func sweepOrphanedLiveStreams() async {
        guard appState.isAuthenticated else { return }
        var targets: [(userID: String, service: JellyfinPlaybackServiceProtocol)] = []
        if let userID = dependencies.activeUserID {
            targets.append((userID, dependencies.jellyfinPlaybackService))
        }
        // A tuner opened on a secondary Combine server sits under that server's user id.
        for session in dependencies.sessionRegistry.participants where !session.isActive && !session.userID.isEmpty {
            targets.append((session.userID, session.playbackService))
        }
        await AsyncSemaphore.Lane.$requestContext.withValue(.background) {
            await LiveTunerLedger.shared.sweep(targets: targets)
        }
    }

    private func performRestore() async {
        #if os(iOS) && DEBUG
        // Capture the checked card before restore can promote a different default server or user.
        if let run = HapticSceneRun.shared, !run.finished {
            HapticSceneProfile.bindActiveProfile(in: dependencies, run: run)
        }
        #endif
        // Restore policy (pointer repair, default-server promotion, migrations, launch routing) lives in SessionRestorer; this view only maps the outcome onto AppState + picker state.
        let outcome = SessionRestorer(env: dependencies).restore()
        let syncSeerr: Bool
        switch outcome {
        case .authenticated(let server, let user):
            appState.setAuthenticated(server: server, user: user)
            Task { await refreshActiveUserIdentity(expectedUserID: user.id) }
            syncSeerr = true
        case .picker(let server, let wantsSeerr):
            PerformanceIntervals.shared.finish(.coldHome, .cancelled)
            launchPickerServer = server
            syncSeerr = wantsSeerr
        case .discovery:
            PerformanceIntervals.shared.finish(.coldHome, .cancelled)
            syncSeerr = false
        }
        guard syncSeerr else { return }

        // Seerr restore (policy in syncSeerrSession), with legacy fallback for pre-0.3.0 logins. Runs
        // AFTER the AppState flip so TabRootView mounts under the splash and loads concurrently with
        // the probe.
        //
        // The live request runs independently of the splash (upstream #122).
        // A LAN-only Seerr off the home network used to park the brand
        // screen for a full thirty second timeout before the tab bar existed. Catalog already reacts
        // to the connection landing late, since it keys on `appState.isSeerrConnected`.
        Task { @MainActor in
            await dependencies.applySeerrSession(
                forJellyfinUserID: appState.activeUser?.id,
                jellyfinServerID: appState.activeServer?.id,
                allowLegacyFallback: true,
                disconnectUnlessConnected: false
            )
        }
    }

    /// Re-runs the parts of the launch restore that need the server, after an outage made their
    /// launch-time results wrong (upstream #122).
    ///
    /// Not the whole restore: the session itself stands, only what it failed to LEARN is missing.
    /// Both calls are the same ones `performRestore` makes, with the same handling, so a recovered
    /// session ends up in the state a launch on a healthy network would have produced.
    private func refreshSessionAfterOutage() async {
        guard appState.isAuthenticated, let user = appState.activeUser else { return }
        await refreshActiveUserIdentity(expectedUserID: user.id)
        guard !Task.isCancelled else { return }

        // allowLegacyFallback matches the launch call: a pre-0.3.0 install whose first launch of the
        // day happened off the network must still get its Seerr session back here.
        await dependencies.applySeerrSession(
            forJellyfinUserID: appState.activeUser?.id,
            jellyfinServerID: appState.activeServer?.id,
            allowLegacyFallback: true,
            disconnectUnlessConnected: false
        )
    }

    /// The first thing a restored session asks the server: who this token resolves to (the Policy
    /// block drives the canDeleteContent gate, and keychain-bootstrapped users carry policy: nil),
    /// and whether it still resolves at all. `expectedUserID` discards the result if a racing profile
    /// switch changed the active user.
    ///
    /// A refused token used to be swallowed here, so a session whose user had been deleted on the
    /// server entered the app and failed one request at a time. Now the container drops that profile
    /// and this lands on the server's picker instead, in one update so the discovery screen never
    /// flashes between the two (upstream #90).
    private func refreshActiveUserIdentity(expectedUserID: String) async {
        guard let serverID = appState.activeServer?.id else { return }
        switch await dependencies.refreshActiveUserDetails(
            expectedUserID: expectedUserID,
            serverID: serverID
        ) {
        case .kept(let fresh):
            if let fresh { appState.activeUser = fresh }
            // The session stands, so its token can speak for the profiles beside it: hold them
            // against the server's own user table.
            if await dependencies.reconcileRememberedProfiles().endedActiveSession {
                launchPickerServer = dependencies.activeServer
                appState.isAuthenticated = false
            }
        case .rejected:
            launchPickerServer = dependencies.activeServer
            appState.isAuthenticated = false
        }
    }
}

#if os(iOS) && DEBUG
@MainActor
enum HapticSceneProfile {
    static let requestedName = ProcessInfo.processInfo.environment["MEDIAFLOW_HAPTIC_PROFILE"]
    private(set) static var expected: ProfileKey?

    static func bindActiveProfile(in dependencies: DependencyContainer, run: HapticSceneRun) {
        guard let requestedName, expected == nil else { return }
        guard !requestedName.isEmpty, let server = dependencies.activeServer,
              let id = dependencies.activeUserID,
              dependencies.listRememberedUsers(serverID: server.id).contains(where: {
                  $0.id == id && $0.serverID == server.id && $0.name == requestedName
              }) else {
            run.fail("profileMismatch")
            return
        }
        expected = ProfileKey(serverID: server.id, userID: id)
    }

    static func matches(_ key: ProfileKey, name: String?) -> Bool {
        guard let requestedName else { return true }
        return key == expected && name == requestedName
    }
}

/// One local, explicitly requested scene per launch. Use the ordinary video
/// player with the active profile's source order and audio-track memory.
private struct HapticSceneLaunch: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @State private var movie: JellyfinItem?
    @State private var present = false
    let run: HapticSceneRun
    let profile: ProfileKey

    var body: some View {
        let session = dependencies.sessionRegistry.active
        let preferences = dependencies.playbackPreferences
        PlayerLauncher(
            isPresented: $present,
            item: present ? movie : nil,
            startFromBeginning: false,
            playbackService: session.playbackService,
            itemService: session.itemService,
            userID: session.userID,
            preferences: preferences,
            trackMemory: dependencies.trackSelectionMemory,
            spoilerPolicy: dependencies.spoilerPolicy(userID: session.userID),
            preferredMediaSourceID: VersionSelection(order: preferences.versionOrder).preferredSourceID(for: movie)
        )
        .task(id: profile) {
            guard run.itemID == nil, !run.isResolving, !run.finished else { return }
            guard HapticSceneProfile.matches(profile, name: appState.activeUser?.name),
                  session.server?.id == profile.serverID, session.userID == profile.userID else {
                run.fail("profileMismatch")
                return
            }
            run.isResolving = true
            defer { run.isResolving = false }
            run.note("movieLookup")
            let result: Result<JellyfinItem?, Error>? = await Deadline.race(.seconds(30)) { @MainActor in
                do {
                    return .success(try await resolveMovie(in: session))
                } catch {
                    return .failure(error)
                }
            }
            guard !Task.isCancelled, !run.finished else { return }
            guard appState.profileKey == profile, appState.isAuthenticated,
                  HapticSceneProfile.matches(profile, name: appState.activeUser?.name),
                  session.server?.id == profile.serverID, session.userID == profile.userID,
                  !PlayerModalPresence.isPlayerActive else {
                run.fail("launchContextChanged")
                return
            }
            switch result {
            case .success(let item?):
                run.itemID = item.id
                movie = item
                run.note("movieResolved")
                present = true
            case .success(nil): run.fail("movieNotFound")
            case .failure(APIError.timeout), nil: run.fail("movieLookupTimeout")
            case .failure: run.fail("movieLookupFailed")
            }
        }
    }

    private func resolveMovie(in session: ServerSession) async throws -> JellyfinItem? {
        let tmdb = run.isF1 ? 911430 : 370172
        let imdb = run.isF1 ? "tt16311594" : "tt2382320"
        let terms: [String?] = run.isF1 ? ["F1", "Ф1", "Формула", nil] : ["Не время умирать", "No Time to Die", nil]
        for term in terms {
            try Task.checkCancellation()
            guard let hit = try await session.itemService.findByProviderIDs(
                userID: profile.userID, tmdbID: tmdb, tvdbID: nil, imdbID: imdb,
                includeItemTypes: [.movie], searchTerm: term
            ) else { continue }
            try Task.checkCancellation()
            let item = try await session.itemService.getItemDetail(userID: profile.userID, itemID: hit.id)
            guard item.type == .movie, !item.isVirtual, item.id == hit.id,
                  item.carriesProviderID("tmdb.\(tmdb)") || item.carriesProviderID("imdb.\(imdb)")
            else { continue }
            return item
        }
        return nil
    }
}
#endif
