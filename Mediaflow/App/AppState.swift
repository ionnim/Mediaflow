import Foundation
import Observation

@Observable
final class AppState {
    /// Single instance (App `@State` + `@Environment` default both resolve here); mirrors DependencyContainer.shared.
    static let shared = AppState()

    var isAuthenticated = false {
        didSet {
            if oldValue && !isAuthenticated && self === Self.shared {
                #if !os(tvOS)
                WidgetAccess.shared.clear()
                #endif
                PerformanceIntervals.shared.cancelAll()
            }
        }
    }
    var activeServer: JellyfinServer?
    var activeUser: JellyfinUser?
    /// Starts `true` so the splash covers the first frame, else the underlying view flashes before AppRouter flips it.
    var isLoading = true

    var activeSeerrServer: SeerrServer?
    var activeSeerrUser: SeerrUser?
    /// Nil until a successful public-settings response has determined how to load artwork.
    private var seerrPublicSettings: SeerrPublicSettings?
    var seerrImageCachingEnabled: Bool? { seerrPublicSettings?.imageCachingEnabled }
    var seerrDiscoverRegion: String {
        [activeSeerrUser?.settings?.discoverRegion, seerrPublicSettings?.discoverRegion]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }?.uppercased() ?? "US"
    }
    /// The Jellyfin profile the Seerr session was connected for. A profile switch moves the active
    /// profile at once and the Seerr user only after its own sync, so anything asking whose requests
    /// these are compares the two.
    private(set) var activeSeerrProfile: ProfileRef?

    private(set) var pendingDeepLink: DeepLinkRequest?

    var pendingSharedTitle: DeepLinkRequest? {
        guard let request = pendingDeepLink, request.destination.isProfileBoundTitle else { return nil }
        return request
    }

    var pendingItemLink: DeepLinkRequest? {
        guard let request = pendingDeepLink, case .item = request.destination else { return nil }
        return request
    }

    /// Kept in memory only. The scene can present it before any Jellyfin profile is signed in.
    var pendingInvitation: JellyfinInvitationLink?
    #if os(iOS)
    var pendingKinopoiskImport: KinopoiskHandoff?
    /// A result selected while Settings or Downloads is up must wait for its sheet to disappear.
    var spotlightWaitingForSheet: UUID?
    var pendingLibraryDownloadsLink: DeepLinkRequest? {
        guard let request = pendingDeepLink, case .libraryDownloads = request.destination else { return nil }
        return request
    }
    /// An external link opens Downloads as a library, separately from the in-app Downloads sheet request.
    var requestedLibraryDownloads: UUID?
    #endif

    /// upstream #81: a screen asks the tab root to switch tabs (the unreachable screen's "Go to Downloads"). TabRootView consumes and clears it.
    var requestedTab: AppTab?
    #if !os(tvOS)
    /// A widget shortcut opens the root, even if its tab was left on a pushed detail.
    var widgetTabRoots: [AppTab: UUID] = [:]
    var spotlightSearch: (id: UUID, profile: ProfileRef, query: String)?
    #endif

    /// iOS: the profile badge asks the router for the profile picker. AppRouter consumes and clears it.
    var requestProfilePicker = false

    /// Bumped by DependencyContainer after a server switch; consumers (Home) observe via `.task(id:)` to clear caches + reload. Int (not Date) so back-to-back switches always change the value.
    var serverDidSwitch: Int = 0

    /// Server id a switch could not resume a session for (upstream #74, the normal state for a server
    /// restored from iCloud with several profiles). AppRouter resolves it into that server's profile
    /// picker and clears it; the current session stands until a profile there is picked.
    var pendingProfilePickerServerID: String?

    /// Name of the profile whose saved sign-in the server refused, set by the paths that drop it
    /// (upstream #90). The picker the session lands on says so once and clears it, so a card that
    /// disappears is explained on the screen it disappeared from.
    var rejectedProfileName: String?

    /// Bumped by the deep-link path to dismiss a presented player before the new sheet, else a TopShelf tap brings the app forward with the stale player on top. Detail views driving a PlayerLauncher clear showPlayer on change.
    var requestPlayerDismissal: Int = 0

    /// iOS: the Search tab was tapped while it was already open, which puts the cursor in the
    /// search field the way the Apple TV app does (upstream #209). SearchView observes the bump.
    var requestSearchFieldFocus: Int = 0

    /// True while a deep-link is in flight; AppRouter overlays a loading view so the prior detail view doesn't flash.
    var isResolvingDeepLink: Bool { pendingDeepLink?.masksPreviousPage == true }

    /// The my-requests panel, a cover on AppRouter's host like the deep-link, What's New and profile
    /// covers; those check it so two covers never race for the same host.
    var isMyRequestsPanelPresented = false

    /// True while this device withholds Local Network access, which makes every LAN server
    /// unreachable from this app alone while the same address still works in Safari (upstream #92).
    /// Written only by `LocalNetworkAccess`, and only after it asked the system rather than read the
    /// error text. AppRouter renders the explanation over everything, because with the permission
    /// off nothing behind it works, and clears the flag when a foreground re-probe disagrees.
    var isLocalNetworkDenied = false

    /// Whether the active Jellyfin server answers from where this device is standing, as measured
    /// by the route probe rather than inferred from a failed request (upstream #122). Written only
    /// by the Jellyfin leg of the route resolve, and deliberately not by the Seerr leg: a LAN-only
    /// Seerr beside a Jellyfin on a public name says nothing about whether Home can load.
    ///
    /// Home reads it to stop waiting for its own timeouts. Offline downloads (#81) becomes the
    /// second consumer, which is why the verdict is app state and not a thrown error: "run this
    /// session against the server or against the disk" is one question asked once at launch, not a
    /// per-request failure, and the same fact must not end up re-derived by a second rule that
    /// drifts from this one.
    var serverReachability: ServerReachability = .unknown

    /// Bumped when something outside a feature has made its last failure obsolete, so everything
    /// that gave up while the server was out of reach tries again. Raised by the return from a Local
    /// Network denial (the permission is back) and by `serverReachability` improving to `.reachable`.
    ///
    /// Read by more than Home, and that is the point (upstream #122). The session learns three things
    /// from the server exactly once, at launch, so a launch that happened while the server was
    /// unreachable never learned them at all: who the token resolves to (profile name, avatar,
    /// permissions), Seerr connectivity and the active profile’s Live TV sources.
    var requestContentReload: Int = 0

    /// True while the fresh-install launch gate is waiting on the first iCloud fetch; SplashView surfaces a status line.
    var isCloudSyncProbing = false

    var isSeerrConnected: Bool {
        activeSeerrServer != nil && activeSeerrUser != nil
    }

    func setAuthenticated(server: JellyfinServer, user: JellyfinUser) {
        let target = ProfileKey(serverID: server.id, userID: user.id)
        if self === Self.shared, isAuthenticated, profileKey != target {
            #if !os(tvOS)
            WidgetAccess.shared.clear()
            #endif
            PerformanceIntervals.shared.sessionChanged(to: target)
        }
        #if !os(tvOS)
        if spotlightSearch?.profile != ProfileRef(serverID: server.id, userID: user.id) { spotlightSearch = nil }
        #endif
        if var request = pendingSharedTitle {
            let profile = ProfileRef(serverID: server.id, userID: user.id)
            if let previous = request.profile, previous != profile {
                pendingDeepLink = nil
            } else if request.profile == nil {
                request.profile = profile
                pendingDeepLink = request
            }
        }
        activeServer = server
        activeUser = user
        isAuthenticated = true
        // A verdict belongs to the server it was measured on. Carrying one across a switch would
        // let the box you just left speak for the one you just picked, for the two seconds until
        // its own probe lands (upstream #122).
        serverReachability = .unknown
    }

    /// Replaces activeUser.name + .policy (preserving other fields) after a profile switch/restore once getCurrentUser() returns the server's own view: policy, else the keychain stub's policy: nil keeps permission-gated UI hidden until logout/login; name, because the keychain bootstrap can carry another server's profile name from an install predating the per-server name resolution.
    func updateActiveUserIdentity(name: String, policy: JellyfinUser.Policy?) {
        guard let current = activeUser else { return }
        activeUser = JellyfinUser(
            id: current.id,
            name: name,
            serverID: current.serverID,
            hasPassword: current.hasPassword,
            primaryImageTag: current.primaryImageTag,
            policy: policy
        )
    }

    /// Whether a session on `session` may transcode video (upstream #202), by the policy of the account
    /// that server knows. The server default (allowed) while that policy has not loaded.
    func canTranscodeVideo(on session: ServerSession?) -> Bool {
        guard let session, !session.isActive else { return activeUser?.canTranscodeVideo ?? true }
        return session.user?.canTranscodeVideo ?? true
    }

    /// Replaces activeServer with a fresh copy (applies an updated version after a server upgrade). id guard so a racing switch doesn't apply another server's data.
    func updateActiveServer(_ server: JellyfinServer) {
        guard activeServer?.id == server.id else { return }
        activeServer = server
    }

    /// Same id-guarded replace as updateActiveServer, for the Seerr server (URL slot edits).
    func updateActiveSeerrServer(_ server: SeerrServer) {
        guard activeSeerrServer?.id == server.id else { return }
        activeSeerrServer = server
    }

    func logout() {
        #if !os(tvOS)
        spotlightSearch = nil
        #endif
        if pendingSharedTitle?.profile != nil { pendingDeepLink = nil }
        activeServer = nil
        activeUser = nil
        isAuthenticated = false
        disconnectSeerr()
    }

    /// External actions supersede the current player, including a launch waiting for a presenter.
    func openExternalDestination(_ destination: DeepLinkRequest.Destination) {
        let masksPreviousPage = if case .item = destination { true } else { false }
        guard openDeepLink(destination, masksPreviousPage: masksPreviousPage) else { return }
        PlayerModalDismisser.dismissActive(logPrefix: "[MediaflowApp]")
        requestPlayerDismissal &+= 1
    }

    @discardableResult
    func openDeepLink(_ destination: DeepLinkRequest.Destination, masksPreviousPage: Bool = false) -> Bool {
        var profile: ProfileRef?
        if destination.isProfileBoundTitle {
            guard pendingSharedTitle?.destination != destination else { return false }
            if isAuthenticated, let server = activeServer, let user = activeUser {
                profile = ProfileRef(serverID: server.id, userID: user.id)
            }
        }
        pendingDeepLink = DeepLinkRequest(destination: destination, masksPreviousPage: masksPreviousPage,
                                          profile: profile)
        return true
    }

    func completeDeepLink(_ id: UUID) {
        if pendingDeepLink?.id == id { pendingDeepLink = nil }
    }

    func setSeerrConnected(
        server: SeerrServer,
        user: SeerrUser,
        publicSettings: SeerrPublicSettings?,
        for profile: ProfileRef?
    ) {
        seerrPublicSettings = publicSettings
        activeSeerrServer = server
        activeSeerrUser = user
        activeSeerrProfile = profile
    }

    func disconnectSeerr() {
        #if !os(tvOS)
        if activeSeerrUser != nil && self === Self.shared { WidgetAccess.shared.clear() }
        #endif
        seerrPublicSettings = nil
        activeSeerrServer = nil
        activeSeerrUser = nil
        activeSeerrProfile = nil
    }
}

extension AppState {
    /// Scope for this session's FilterCache entries; nil before a user is resolved, which leaves a grid uncached rather than cached under a guess. The serverID fallback mirrors HomeViewModel's own, so the tile precompute and the grid it pre-warms land on one identity.
    var cacheIdentity: CacheIdentity? {
        guard let userID = activeUser?.id else { return nil }
        return CacheIdentity(serverID: activeServer?.id ?? userID, userID: userID)
    }

    /// The profile whose settings are live. Same serverID fallback as `cacheIdentity`, so Home, its
    /// grids and the settings registry all land on one scope.
    var profileKey: ProfileKey? {
        guard let userID = activeUser?.id else { return nil }
        return ProfileKey(serverID: activeServer?.id ?? userID, userID: userID)
    }
}
