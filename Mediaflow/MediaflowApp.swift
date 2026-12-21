import SwiftUI
#if !os(tvOS)
import CoreSpotlight
#endif
import AetherEngine
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

#if os(iOS)
/// Drives app orientation: the app rotates freely on iPhone; a fullscreen player session narrows it
/// via PlayerOrientation.playerMask (nil in follow mode = free rotation); iPad allows all. The
/// delegate method overrides Info.plist at runtime.
final class OrientationAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        if UIDevice.current.userInterfaceIdiom == .pad { return .all }
        return PlayerOrientation.playerMask ?? .allButUpsideDown
    }

    /// upstream #81: iOS relaunches the app to deliver background download events. The container
    /// recreates the session on launch; this handler is called once the session reports that every
    /// event has been delivered.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        if identifier == AssistantModelTransfer.sessionID {
            DownloadRelaunch.store(completionHandler, for: identifier)
            _ = AssistantModelStore.shared
            return
        }
        guard DownloadSessionDelegate.identifiers.contains(identifier) else { completionHandler(); return }
        DownloadRelaunch.store(completionHandler, for: identifier)
    }
}

#endif

#if os(iOS) || os(tvOS)
private struct WindowAppearance: UIViewRepresentable {
    let appearance: InterfaceAppearance

    func makeUIView(context: Context) -> AppearanceView {
        let view = AppearanceView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: AppearanceView, context: Context) {
        view.style = switch appearance {
        case .automatic: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }

    final class AppearanceView: UIView {
        var style: UIUserInterfaceStyle = .unspecified {
            didSet { applyStyle() }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            applyStyle()
        }

        private func applyStyle() {
            // Apply the profile mode to this window and its open presentations. Clearing the
            // override lets UIKit follow changes to the system appearance again.
            guard let window, window.overrideUserInterfaceStyle != style else { return }
            window.overrideUserInterfaceStyle = style
        }
    }
}
#endif

#if os(tvOS)
final class TVAssistantDownloadDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == AssistantModelTransfer.sessionID else { completionHandler(); return }
        DownloadRelaunch.store(completionHandler, for: identifier)
        _ = AssistantModelStore.shared
    }
}
#endif

private struct MediaflowWindowTheme: ViewModifier {
    let appearance: AppearancePreferences
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let theme = appearance.resolvedTheme(for: colorScheme)
        content
            .environment(\.appearanceTheme, theme)
            .tint(theme.palette.control.color)
            #if os(tvOS)
            .task(id: theme.palette.control.hex) {
                TopShelfAccent.write(theme.palette.control.hex)
                TopShelfRefresher.invalidate()
            }
            #endif
    }
}

@main
struct MediaflowApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(OrientationAppDelegate.self) private var orientationDelegate
    #elseif os(tvOS)
    @UIApplicationDelegateAdaptor(TVAssistantDownloadDelegate.self) private var assistantDownloadDelegate
    #endif

    // Shared singletons, NOT fresh instances: SwiftUI may build the App value and the @Environment default separately, and a fresh DependencyContainer spawns a zombie MusicPlaybackCoordinator that clears system Now-Playing on every engine state change.
    @State private var appState: AppState
    @State private var dependencies: DependencyContainer
    @Environment(\.scenePhase) private var appPhase

    init() {
        PerformanceIntervals.shared.launch()
        let appState = AppState.shared
        let dependencies = DependencyContainer.shared
        _appState = State(initialValue: appState)
        _dependencies = State(initialValue: dependencies)

        // Back-wire so switchServer/removeServer can bump serverDidSwitch; must run before any switch fires.
        dependencies.appState = appState

        // Now that appState is wired, connect the pending-requests monitor (reads appState + Seerr service).
        dependencies.wirePendingRequestsMonitor()
        dependencies.wireMyRequestsWatcher()
        dependencies.seerrRejectionHandler.start()
        #if !os(macOS)
        let watcherDeps = dependencies
        MyRequestsBackgroundRefresh.register {
            let watcher = watcherDeps.myRequestsWatcher
            await watcherDeps.restoreSeerrSessionForBackgroundLaunch()
            if await BackgroundRefreshTask.waitFor({ watcher.isEnabled }) {
                watcher.reloadForActiveProfile()
                await watcher.refresh()
                await watcherDeps.syncAppIconBadge()
            }
            return MyRequestsBackgroundRefresh.keepScheduling(
                scope: watcherDeps.myRequestsScope,
                notifyEnabled: { watcherDeps.seerrNotificationPreferences.notifyMyRequests(scope: $0) }
            )
        }
        #endif

        #if os(iOS)
        // Register the background refresh that fires a local notification when new requests await approval.
        let deps = dependencies
        SpotlightBackground.register(deps)
        PendingRequestsBackgroundRefresh.register {
            let prefs = deps.seerrNotificationPreferences
            guard prefs.notifyPendingRequests else { return false }
            await deps.restoreSeerrSessionForBackgroundLaunch()
            // Without the session the monitor has nothing to count, and the chain would reschedule blind (PTD-204).
            _ = await BackgroundRefreshTask.waitFor { deps.pendingRequestsMonitor.isEligible() }
            await PendingRequestsSync.refreshAndSync(
                monitor: deps.pendingRequestsMonitor,
                preferences: prefs,
                jellyfinServerID: deps.activeServer?.id,
                jellyfinUserID: deps.activeUserID,
                syncBadge: { await deps.syncAppIconBadge() }
            )
            return true
        }
        // Show notifications as banners even while the app is foregrounded.
        PendingRequestsNotifier.configureForegroundPresentation()
        #endif

        #if os(macOS)
        MacPlayerWindowSession.installTerminationHook()
        #endif

        // Hand the live AppState/DependencyContainer to the intent layer so AppIntent.perform() drives navigation without rebuilding its own DI graph.
        IntentBridge.bind(appState: appState, dependencies: dependencies)

        // Cloud sync: attach after the container is fully built, then register
        // for the silent CloudKit pushes that drive near-real-time propagation.
        #if !MEDIAFLOW_IOS_LOCAL && !MEDIAFLOW_TVOS_LOCAL
        dependencies.attachCloudSync()
        Task { @MainActor in
            #if canImport(UIKit)
            UIApplication.shared.registerForRemoteNotifications()
            #elseif canImport(AppKit)
            NSApplication.shared.registerForRemoteNotifications()
            #endif
        }
        #endif

        // Wire AetherEngine diagnostics into LogTap on EVERY build, App Store included: a playback bug
        // reported after 1.0 is only cheap to fix if the reporter can read the engine's own lines out of
        // Settings > Diagnostic Log instead of needing a Mac and a TestFlight seat. `.verbose` lines stay
        // out of this by construction (EngineLog sends those to OSLog .debug only), and LogTap.note strips
        // credentials on the way in, since a log this reachable is a log that gets pasted into an issue.
        EngineLog.handler = { line in
            LogTap.shared.note(line)
        }
        LogTap.shared.note(LogTap.environmentLine)

        // Same door for the Top Shelf code the app runs itself (the pre-render pass). What the extension
        // logged in its own process comes in from a file, on every activation, because the shelf runs
        // while the app is in the background.
        ShelfLog.sink = { line in
            LogTap.shared.note(line)
        }
        NotificationCenter.default.addObserver(forName: AppActivity.didBecomeActive,
                                               object: nil, queue: nil) { _ in
            LogTap.shared.importShelfLines()
        }

        // A measurement that outlives the app: the in-memory buffer is 300 lines and is wiped on
        // every launch, so a session that ends with a force-quit, a reboot, or an hour of standby
        // comes back holding the aftermath and none of the transition. Off by default, armed here
        // when the switch under the diagnostic log is on (AE#597).
        LogTap.fileSinkEnabled = UserDefaults.standard.bool(forKey: LogTap.fileSinkDefaultsKey)
        if LogTap.fileSinkEnabled { LogTap.startFileSink() }

        // The engine's own fetches, and AVPlayer's behind the AE#495 relay, answer a server-trust
        // challenge from the same pin store the app's sessions read. Same fingerprint, same
        // comparison, so browsing and playback cannot disagree about one origin: without this a
        // self-signed server would list its library and then refuse to play a frame.
        EngineTLS.serverTrustEvaluator = { space in
            guard let trust = space.serverTrust,
                  let offered = CertificateFingerprint.sha256(ofLeafIn: trust)
            else { return false }
            let host = ServerTrustStore.hostKey(host: space.host, port: space.port)
            return ServerTrustDelegate.shared.store.pinnedFingerprint(forHost: host) == offered
        }

        // Let the network layer raise the Local Network state without knowing what an AppState is
        // (upstream #92). Any request against a LAN server can be the one that finds out, so the
        // answer travels this way rather than up one call stack that happened to notice.
        #if os(iOS)
        let state = appState
        LocalNetworkAccess.onDenial = { state.isLocalNetworkDenied = true }
        #endif

        // Re-derive the cached TestFlight/sandbox flag from StoreKit 2; takes effect next launch (see LogTap.isDiagnosticBuild).
        Task {
            await LogTap.refreshDiagnosticBuildFlag()
        }
    }

    var body: some Scene {
        let appearance = dependencies.appearancePreferences
        #if os(tvOS)
        let interfaceAppearance = InterfaceAppearance.dark
        #elseif os(iOS)
        let interfaceAppearance = appearance.platformAppearance
        #endif
        WindowGroup {
            AppRouter()
                .phoneLandscapeKeepsPhoneLayout()
                .environment(\.appState, appState)
                .environment(\.dependencies, dependencies)
                .modifier(MediaflowWindowTheme(appearance: appearance))
                #if os(iOS) || os(tvOS)
                .background {
                    WindowAppearance(appearance: interfaceAppearance)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                #else
                .preferredColorScheme(.dark)
                .task(id: dependencies.appIconPreferences.preferredID) {
                    await dependencies.appIconPreferences.restoreDockIcon()
                }
                #endif
                // Same bridge, same reason: the extension cannot read the app's preferences.
                .task(id: dependencies.appearancePreferences.showTopShelfRow) {
                    TopShelfEnabled.write(dependencies.appearancePreferences.showTopShelfRow)
                }
                // Third crossing of the same bridge. The shelf is redrawn afterwards because the
                // cells it is holding were built from the old choice and nothing else will ask.
                // Fourth crossing: an episode title the app veils must not sit on the home screen.
                .task(id: dependencies.spoilerPolicy(userID: appState.activeUser?.id).topShelfTitleVeil) {
                    let veil = dependencies.spoilerPolicy(userID: appState.activeUser?.id).topShelfTitleVeil
                    guard veil != TopShelfTitleVeil.read() else { return }
                    TopShelfTitleVeil.write(veil)
                    TopShelfRefresher.invalidate()
                }
                .task(id: dependencies.appearancePreferences.topShelfImage) {
                    TopShelfArtwork.write(rawValue: dependencies.appearancePreferences.topShelfImage.rawValue)
                    TopShelfRefresher.invalidate()
                }
                // Fifth crossing: a show hidden from Home's rows stays off the shelf as well.
                .task(id: appState.profileKey) { mirrorHiddenShowsToShelf() }
                .onReceive(NotificationCenter.default.publisher(for: .homeConfigDidChange)) { _ in
                    mirrorHiddenShowsToShelf()
                }
                .onReceive(NotificationCenter.default.publisher(for: .cloudSyncDidApplyChanges)) { _ in
                    mirrorHiddenShowsToShelf()
                }
                #if os(iOS) || os(tvOS)
                .onChange(of: appState.profileKey, initial: true) { _, profile in
                    dependencies.mobileAssistantPreparation.synchronize(profile: profile)
                    dependencies.mobileAssistantSearch.synchronize(profile: profile, modelRevision: AssistantModelStore.shared.revision)
                }
                .onChange(of: AssistantModelStore.shared.revision) { _, revision in
                    dependencies.mobileAssistantSearch.synchronize(profile: appState.profileKey, modelRevision: revision)
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                    dependencies.mobileAssistantSearch.willResignActive()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                    dependencies.mobileAssistantSearch.didEnterBackground()
                }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    dependencies.mobileAssistantSearch.didBecomeActive()
                }
                #endif
                #if !os(tvOS)
                .modifier(SpotlightLifecycle(dependencies: dependencies, appState: appState))
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    guard let route = SpotlightRoute(activity: activity) else { return }
                    openDestination(.spotlight(route))
                }
                #endif
                .onOpenURL { url in
                    handleDeepLink(url)
                }
                .sheet(item: Binding(
                    get: { appState.isLoading ? nil : appState.pendingInvitation },
                    set: { appState.pendingInvitation = $0 }
                )) { invitation in
                    InvitationRegistrationView(invitation: invitation)
                        .environment(\.appState, appState)
                        .environment(\.dependencies, dependencies)
                        .modifier(MediaflowWindowTheme(appearance: appearance))
                }
                #if os(macOS)
                // Artwork runs up to the window's top edge with only the traffic lights over it;
                // the sidebar already names where you are, so the title is noise.
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                // Hidden on the window rather than removed from the toolbar: `.toolbar(removing:
                // .title)` changed how the toolbar lays out, and with the sidebar collapsed its
                // toggle went into the overflow menu at the far right. The window keeps its title
                // for the Window menu and Mission Control.
                .navigationTitle(Text(verbatim: ""))
                #endif
        }
        .onChange(of: appPhase) { _, phase in
            if phase == .background { PerformanceIntervals.shared.cancelAll() }
        }
        #if os(macOS)
        // Wide enough for the sidebar plus a poster grid that is not one column, which is the shape
        // every library screen was laid out for.
        .defaultSize(width: 1280, height: 820)
        .commands { BackCommands() }
        // Restoration alone can bring back nothing: quit with only the player window open and the
        // next launch restores that one, which opts out of restoring, and no window at all.
        .defaultLaunchBehavior(.presented)
        #endif

        #if os(macOS)
        MacPlayerWindowScene()
        MacAboutWindowScene()

        MacSettingsWindowScene {
            MacSettingsWindowContent()
                .environment(\.appState, appState)
                .environment(\.dependencies, dependencies)
                .modifier(MediaflowWindowTheme(appearance: appearance))
                .preferredColorScheme(.dark)
        }
        #endif
    }

    /// Writes only on a change: the home-config signal fires for every row edit too, and each
    /// write would otherwise ask the shelf to reload.
    private func mirrorHiddenShowsToShelf() {
        guard let profile = appState.profileKey else { return }
        let mirror = DroppedSeriesStore.shelfMirror(for: profile)
        guard mirror != TopShelfHiddenShows.read() else { return }
        TopShelfHiddenShows.write(mirror)
        TopShelfRefresher.invalidate()
    }

    /// Passes incoming links to AppRouter. Dismisses any active player synchronously so its
    /// foreground reload cannot delay opening the linked item.
    private func handleDeepLink(_ url: URL) {
        #if os(iOS)
        if let handoff = KinopoiskHandoff(url: url) {
            appState.pendingKinopoiskImport = handoff
            return
        }
        #endif
        if let invitation = JellyfinInvitationLink.parse(url) {
            guard appState.pendingInvitation == nil else { return }
            PlayerModalDismisser.dismissActive(logPrefix: "[MediaflowApp]")
            appState.requestPlayerDismissal &+= 1
            appState.pendingInvitation = invitation
            return
        }
        guard let route = DeepLinkRequest.Destination.parse(url) else { return }
        openDestination(route)
    }

    private func openDestination(_ route: DeepLinkRequest.Destination) {
        let masksPreviousPage = if case .item = route { true } else { false }
        guard appState.openDeepLink(route, masksPreviousPage: masksPreviousPage) else { return }
        PlayerModalDismisser.dismissActive(logPrefix: "[MediaflowApp]")
        appState.requestPlayerDismissal &+= 1
    }
}
