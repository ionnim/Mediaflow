import SwiftUI

/// Shown on cold launch when the user has multiple remembered
/// profiles for the active server. Picking a card re-uses the
/// cached token via `switchToUser`, no password re-entry.
///
/// Long-pressing a card opens a confirm-to-forget menu. The
/// "Add another profile" button jumps straight to LoginView for
/// the same server (server discovery is already done).
struct LaunchProfilePickerView: View {
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass

    let server: JellyfinServer
    /// The picker opens at launch, when switching servers, or from the profile chooser.
    enum Context { case launch, switchServer, chooser }
    var context: Context = .launch
    /// Called when a presented picker finishes.
    var onFinished: (() -> Void)? = nil

    @State private var rememberedUsers: [RememberedUser] = []
    @State private var navigateToAddProfile = false
    @State private var switchError: String?
    /// upstream #81: a profile with downloads on this device, waiting for the viewer to confirm.
    @State private var pendingForget: RememberedUser?
    /// Set when this picker is the screen a refused profile landed on; its own alert, because the
    /// switch-failed title would be describing something the user never did (upstream #90).
    @State private var rejectionNotice: String?
    @State private var showServerSwitchSheet = false
    @State private var showAddServerFlow = false
    #if os(iOS) && DEBUG
    @State private var requestedSceneProfile = false
    #endif

    /// Anchors the focus scope so cold-launch focus lands on a profile card, not the server-switch button (issue #25).
    @Namespace private var focusNamespace

    var body: some View {
        ThemeNavigationStack {
            VStack(spacing: 40) {
                header

                profileGrid

                serverSwitchButton

                addProfileButton
                    .focusSectionCompat()
            }
            .focusScopeCompat(focusNamespace)
            #if os(iOS)
            .toolbar {
                if context == .chooser {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(role: .close) { onFinished?() }
                    }
                }
            }
            #endif
            .screenContentInset()
            .scrollsWhenTooTall()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationDestination(isPresented: $navigateToAddProfile) {
                UserPickerView(server: server)
                    .themedNavigationDestination()
            }
            .alert(
                String(localized: "profile.switch.failed.title",
                       defaultValue: "Couldn't switch profile"),
                isPresented: Binding(
                    get: { switchError != nil },
                    set: { if !$0 { switchError = nil } }
                ),
                presenting: switchError
            ) { _ in
                Button(String(localized: "common.ok", defaultValue: "OK")) {
                    switchError = nil
                }
            } message: { message in
                Text(message)
            }
            .alert(
                String(localized: "profile.rejected.title",
                       defaultValue: "Profile removed"),
                isPresented: Binding(
                    get: { rejectionNotice != nil },
                    set: { if !$0 { rejectionNotice = nil } }
                ),
                presenting: rejectionNotice
            ) { _ in
                Button(String(localized: "common.ok", defaultValue: "OK")) {
                    rejectionNotice = nil
                }
            } message: { message in
                Text(message)
            }
            .confirmsForgettingDownloads($pendingForget, message: { user in
                dependencies.messageWithDownloadWarning(
                    "", scope: .profile(serverID: user.serverID, userID: user.id))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }, perform: { user in
                user.id == activeSessionUserID ? commitSignOutOfCurrentProfile() : commitForget(user)
            })
            .onAppear {
                reloadProfiles()
                showRejectionNoticeIfAny()
            }
            // Hold the cards against the server's own user table: a profile deleted there used to
            // keep its card in here forever, and picking it entered a session the server answers
            // nothing for (upstream #90).
            .task {
                guard dependencies.activeServer?.id == server.id else { return }
                let reconcile = await dependencies.reconcileRememberedProfiles()
                #if os(iOS) && DEBUG
                defer { selectSceneProfileIfRequested() }
                #endif
                guard reconcile.dropped > 0 else { return }
                reloadProfiles()
                // The pass can find that the session this screen is sitting on top of is the one
                // the server dropped, which is what this picker is here to catch (upstream #90).
                if reconcile.endedActiveSession, appState.isAuthenticated {
                    // This cover is going away with the session, so the notice stays on AppState
                    // and is spent on the picker AppRouter raises in its place.
                    dependencies.requestSessionReroute()
                    onFinished?()
                } else {
                    showRejectionNoticeIfAny()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .cloudSyncDidApplyChanges)) { _ in
                reloadProfiles()
            }
            // Add-profile or add-server from a presented picker authenticates underneath
            // (setAuthenticated without a serverDidSwitch bump); drop the cover instead of
            // stranding the user on the picker until they tap the now-active card.
            .onReceive(NotificationCenter.default.publisher(for: .loginDidComplete)) { _ in
                if context != .launch { onFinished?() }
            }
            .menuPresentation(isPresented: $showServerSwitchSheet, panel: .plain) {
                ServerSwitchSheet(
                    onAddServer: {
                        showAddServerFlow = true
                    },
                    onSwitched: { switched in
                        // Only a switch that happened drops the cover: serverDidSwitch authenticates
                        // underneath it. One that deferred to another server's picker (upstream #74) must
                        // leave it standing, else this cover dismisses into the one AppRouter is about to
                        // raise. Launch context re-resolves through AppRouter's launchPickerServer.
                        if switched { onFinished?() }
                    }
                )
            }
            .fullScreenCoverCompat(isPresented: $showAddServerFlow) {
                ServerDiscoveryView(addMode: true) {
                    showAddServerFlow = false
                }
                .themedPresentationBackground()
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 12) {
            Text(server.name)
                .font(.title2)
                .fontWeight(.semibold)

            Text(String(
                localized: "profile.launch.subtitle",
                defaultValue: "Who's watching?"
            ))
            .font(.body)
            .foregroundStyle(.secondary)

            // The removal menu is a long press with nothing on screen pointing at it, which on tvOS
            // is a gesture nobody finds by accident (upstream #90).
            if !rememberedUsers.isEmpty {
                Text(String(
                    localized: "profile.launch.removeHint",
                    defaultValue: "Long-press a profile to remove it."
                ))
                .font(.caption)
                .foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: - Server switch

    private var serverSwitchButton: some View {
        Button(action: { gateThenServerSwitch() }) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("multiServer.picker.header.label", bundle: .main)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(server.name)
                        .font(.headline)
                    Text(server.url.host() ?? server.url.absoluteString)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 12)
                Image(systemName: "arrow.left.arrow.right")
                    .font(.callout)
                    .foregroundStyle(.tint)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        #if os(tvOS)
        .buttonStyle(.card)
        #else
        .buttonStyle(.plain)
        #endif
        .frame(maxWidth: 560)
    }

    // MARK: - Grid

    private var profileGrid: some View {
        #if os(tvOS)
        let maxCols = 5
        #else
        let maxCols = hSizeClass == .compact ? 2 : 4
        #endif
        let columnCount = max(1, min(rememberedUsers.count, maxCols))
        let m = LayoutMetrics.current(hSizeClass)
        return HStack(spacing: 0) {
            Spacer(minLength: 0)
            LazyVGrid(
                columns: Array(
                    repeating: GridItem(.fixed(m.profileCardSize.width), spacing: 28),
                    count: columnCount
                ),
                spacing: 32
            ) {
                ForEach(rememberedUsers) { user in
                    let isCurrent = user.id == activeSessionUserID
                    RememberedProfileCard(
                        user: user,
                        server: server,
                        isCurrent: isCurrent,
                        // The signed-in profile takes the session with it, so its menu says so
                        // (upstream #90). A plain forget would leave the active token behind and
                        // SessionRestorer's migration block would resurrect the entry next launch.
                        removal: removal(for: user, isCurrent: isCurrent),
                        onSelect: { select(user) },
                        onLongPress: {
                            if isCurrent {
                                signOutOfCurrentProfile()
                            } else {
                                forget(user)
                            }
                        }
                    )
                    // Pre-focus default profile, else the active-session profile, else the first card (issues #25, #41).
                    .prefersDefaultFocusCompat(isPreferredDefault(user), in: focusNamespace)
                }
            }
            Spacer(minLength: 0)
        }
        .focusSectionCompat()
    }

    private func isPreferredDefault(_ user: RememberedUser) -> Bool {
        user.id == ProfilePickerOrdering.preferredFocusID(
            users: rememberedUsers,
            defaultID: dependencies.authPreferences.defaultUserID(serverID: server.id),
            activeID: activeSessionUserID
        )
    }

    // MARK: - Add Profile

    private var addProfileButton: some View {
        Button {
            gateThenAddProfile()
        } label: {
            Label {
                Text(String(
                    localized: "profile.addAnother",
                    defaultValue: "Add another profile"
                ))
            } icon: {
                Image(systemName: "plus.circle")
            }
            .font(.body)
            .padding(.horizontal, 28)
            .padding(.vertical, 14)
        }
        // Same SettingsTileButtonStyle tint trap as ProfileSettingsView addProfileButton: default tvOS bordered style fills with tint and bleeds it into the Label; tile style keeps the label in primary foreground.
        .buttonStyle(SettingsTileButtonStyle())
    }

    // MARK: - Actions

    #if os(iOS) && DEBUG
    private func selectSceneProfileIfRequested() {
        guard context == .launch, !Task.isCancelled, !requestedSceneProfile, !appState.isAuthenticated,
              let run = HapticSceneRun.shared, !run.finished, run.itemID == nil,
              let expected = HapticSceneProfile.expected else { return }
        requestedSceneProfile = true
        guard rejectionNotice == nil, !navigateToAddProfile, !showServerSwitchSheet, !showAddServerFlow,
              server.id == expected.serverID, dependencies.activeServer?.id == server.id,
              activeSessionUserID == expected.userID,
              let user = dependencies.listRememberedUsers(serverID: server.id).first(where: {
                  $0.id == expected.userID && $0.serverID == server.id
              }), HapticSceneProfile.matches(expected, name: user.name) else {
            run.fail("profileMismatch")
            return
        }
        run.note("selectingProfile")
        select(user) // Same entry point as tapping the checked card, including the PIN challenge.
    }
    #endif

    private func select(_ user: RememberedUser) {
        // Selecting the active profile in the chooser dismisses it without switching sessions.
        if context == .chooser, user.id == activeSessionUserID {
            onFinished?()
            return
        }
        // An entry-locked profile always costs the PIN, a locked-in one enters free, and an open
        // one costs it only as the far side of the leave-lock.
        if dependencies.parentalGateRequired(forActivatingUserID: user.id,
                                              serverID: server.id) {
            let reason = dependencies.parentalGateReason(forActivatingUserID: user.id,
                                                         serverID: server.id)
            Task {
                let unlocked = await dependencies.parentalGate.challenge(reason: reason)
                if unlocked { performSelect(user) }
            }
        } else {
            performSelect(user)
        }
    }

    private func performSelect(_ user: RememberedUser) {
        do {
            // switchToUser drops the image cache itself; filter pages need no wipe, they carry the identity that fetched them.
            try dependencies.switchToUser(user, server: server)
            let jf = JellyfinUser(
                id: user.id,
                name: user.name,
                serverID: server.id,
                hasPassword: nil,
                primaryImageTag: user.imageTag,
                policy: nil
            )
            // Read the server back rather than reusing the captured copy: an iCloud record applied
            // since this view was built may have changed its URL slots (upstream #45).
            appState.setAuthenticated(server: dependencies.activeServer ?? server, user: jf)

            // Restore this profile's own remembered Seerr session (else Catalog shows the "set up Seerr" empty state).
            Task { await restoreSeerrForProfile(userID: user.id, serverID: server.id) }
            // Backfill missing PrimaryImageTag + the server-side Policy block (drives the File Management gate) from /Users/Me, else the delete button stays hidden after switching back.
            Task { await refreshUserDetails(userID: user.id, serverID: server.id) }
            onFinished?()
        } catch {
            switchError = ErrorText.user(for: error)
        }
    }

    private func gateThenServerSwitch() {
        guard dependencies.parentalControlsActive() else { showServerSwitchSheet = true; return }
        Task {
            if await dependencies.parentalGate.challenge(reason: .serverManagement) {
                showServerSwitchSheet = true
            }
        }
    }

    private func gateThenAddProfile() {
        guard dependencies.parentalControlsActive() else { navigateToAddProfile = true; return }
        Task {
            if await dependencies.parentalGate.challenge(reason: .serverManagement) {
                navigateToAddProfile = true
            }
        }
    }

    private func refreshUserDetails(userID: String, serverID: String) async {
        // Fetch + persistence live in the container; this view only applies the refreshed user to AppState.
        switch await dependencies.refreshActiveUserDetails(
            expectedUserID: userID,
            serverID: serverID
        ) {
        case .kept(let fresh):
            if let fresh { appState.activeUser = fresh }
        case .rejected:
            // The picked profile's token is dead and no password could replace it, so the container
            // dropped it. Hand routing back to AppRouter, which lands on this server's picker again,
            // where the notice is shown (upstream #90).
            dependencies.requestSessionReroute()
            onFinished?()
        }
    }

    private func restoreSeerrForProfile(userID: String, serverID: String) async {
        // allowLegacyFallback mirrors AppRouter launch-restore: a pre-0.3.0 install on the picker has only the legacy global Seerr entry, else it never bridges to a scoped copy here.
        await dependencies.applySeerrSession(
            forJellyfinUserID: userID,
            jellyfinServerID: serverID,
            allowLegacyFallback: true
        )
    }

    /// The profile the active session points at. `AppState.activeUser` may not be populated at the
    /// picker, so read the keychain for this server directly.
    private var activeSessionUserID: String? {
        try? dependencies.keychainService.loadString(for: KeychainKeys.userID(serverID: server.id))
    }

    private func reloadProfiles() {
        rememberedUsers = ProfilePickerOrdering.orderedForPicker(
            dependencies.listRememberedUsers(serverID: server.id),
            activeID: activeSessionUserID
        )
    }

    /// A profile the server refused is dropped wherever the refusal was noticed, which is rarely
    /// this screen. The notice travels on AppState and is spent here, on the picker the session
    /// lands on (upstream #90).
    private func showRejectionNoticeIfAny() {
        guard let name = appState.rejectedProfileName else { return }
        appState.rejectedProfileName = nil
        rejectionNotice = String(
            format: String(
                localized: "profile.rejected.detail %@",
                defaultValue: "The server refused the saved sign-in for %@, so the profile was removed from this device. Sign in again if the account still exists."
            ),
            name
        )
    }

    /// What long-pressing a card offers. The signed-in profile can go too, it just takes the session
    /// with it; a card that is another server's current pointer cannot (this device would keep that
    /// server's token with nothing remembering it, and the next launch there would resurrect the
    /// entry through SessionRestorer's migration).
    private func removal(for user: RememberedUser, isCurrent: Bool) -> RememberedProfileCard.Removal {
        guard isCurrent else { return .forget }
        return dependencies.activeServer?.id == server.id ? .signOut : .unavailable
    }

    private func signOutOfCurrentProfile() {
        guard dependencies.activeServer?.id == server.id else { return }
        // Same question the forget paths ask when the profile has downloads (audit review R-W2-2).
        if let current = rememberedUsers.first(where: { $0.id == activeSessionUserID }),
           DownloadCleanup.usage(.profile(serverID: server.id, userID: current.id), store: dependencies.downloadStore).items > 0 {
            pendingForget = current
            return
        }
        commitSignOutOfCurrentProfile()
    }

    private func commitSignOutOfCurrentProfile() {
        guard dependencies.activeServer?.id == server.id else { return }
        Task {
            await dependencies.signOutOfActiveProfileAndPurgeDownloads()
            reloadProfiles()
            onFinished?()
        }
    }

    private func forget(_ user: RememberedUser) {
        // The signed-in profile goes through signOutOfActiveProfile instead: a plain forget would
        // leave the active token in the keychain and SessionRestorer's migration block would
        // resurrect the entry on the next launch.
        guard user.id != activeSessionUserID else { return }
        // Not an escape route, the card cannot be re-entered without its password either way, but
        // without this a child at the picker can delete the cards they are being kept out of.
        guard dependencies.parentalControlsActive() else { performForget(user); return }
        Task {
            if await dependencies.parentalGate.challenge(reason: .serverManagement) {
                performForget(user)
            }
        }
    }

    private func performForget(_ user: RememberedUser) {
        if DownloadCleanup.usage(.profile(serverID: server.id, userID: user.id), store: dependencies.downloadStore).items > 0 {
            pendingForget = user
            return
        }
        commitForget(user)
    }

    private func commitForget(_ user: RememberedUser) {
        Task {
            do {
                try await dependencies.forgetUserAndPurgeDownloads(id: user.id, serverID: server.id)
                reloadProfiles()
            } catch {
                switchError = ErrorText.user(for: error)
            }
        }
    }
}

// MARK: - Card

/// Circular avatar + name card with long-press-to-forget. Matches UserPickerCard for consistency between the two pickers.
struct RememberedProfileCard: View {
    /// What the long-press menu offers for this card. The signed-in profile can be removed too, it
    /// just ends the session with it; `unavailable` draws no menu at all, which is what a card whose
    /// removal would leave a half-torn-down session behind gets (upstream #90). Before that it drew a
    /// "Remove profile" item whose action the callers dropped on the floor.
    enum Removal { case forget, signOut, unavailable }
    enum Presentation { case tile, settingsRow }

    let user: RememberedUser
    let server: JellyfinServer
    /// Marks the active session: green checkmark badge + idle ring so the current login is spottable in an otherwise-identical grid.
    var isCurrent: Bool = false
    var removal: Removal = .forget
    let onSelect: () -> Void
    let onLongPress: () -> Void
    /// Adds "Sign out on all devices" below the removal item; nil leaves the menu as it was.
    var onSignOutEverywhere: (() -> Void)? = nil
    var presentation = Presentation.tile

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @FocusState private var isFocused: Bool

    private var diameter: CGFloat { hSizeClass == .compact ? 110 : 160 }

    var body: some View {
        // The menu is attached or it is not; no branch inside it, so a card never swaps identity
        // (and its focus with it) while the picker is on screen.
        if removal == .unavailable {
            card
        } else {
            card
                // Long-press opens a context menu; tapping the item is the explicit confirm against accidental deletion.
                .contextMenu {
                    Button(role: .destructive, action: onLongPress) {
                        if removal == .signOut {
                            Label(
                                String(localized: "profile.signOut.confirm.short",
                                       defaultValue: "Sign out and remove"),
                                systemImage: "rectangle.portrait.and.arrow.right"
                            )
                        } else {
                            Label(
                                String(localized: "profile.forget.confirm.short",
                                       defaultValue: "Remove profile"),
                                systemImage: "trash"
                            )
                        }
                    }
                    if let onSignOutEverywhere {
                        Button(role: .destructive, action: onSignOutEverywhere) {
                            Label(
                                String(localized: "profile.signOutEverywhere.action",
                                       defaultValue: "Sign out on all devices"),
                                systemImage: "person.crop.circle.badge.xmark"
                            )
                        }
                    }
                }
        }
    }

    @ViewBuilder
    private var card: some View {
        #if os(iOS) || os(tvOS)
        if presentation == .settingsRow {
            settingsRow
        } else {
            tile
        }
        #else
        tile
        #endif
    }

    #if os(iOS) || os(tvOS)
    private var settingsRow: some View {
        Button(action: onSelect) {
            #if os(tvOS)
            let size: CGFloat = 56
            #else
            let size: CGFloat = 44
            #endif
            HStack(spacing: 12) {
                ProfileAvatar(name: user.name, url: profileImageURL, diameter: size, font: .headline,
                              fill: AnyShapeStyle(.primary.opacity(0.10)))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: user.name)
                    if isCurrent {
                        Text("settings.mobile.profile.active")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: isCurrent ? "checkmark" : "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(isCurrent ? .primary : .tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 7)
            #if os(tvOS)
            .padding(.horizontal, 22)
            .frame(minHeight: 76)
            #endif
            .foregroundStyle(.primary)
            .contentShape(Rectangle())
        }
        #if os(tvOS)
        .buttonStyle(SettingsTileButtonStyle())
        #else
        .buttonStyle(.plain)
        #endif
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityIdentifier("settings.profiles.\(user.id)")
    }
    #endif

    private var tile: some View {
        Button(action: onSelect) {
            VStack(spacing: 16) {
                avatar
                Text(user.name)
                    .font(.body)
                    .fontWeight(.medium)
                    .lineLimit(1)
            }
        }
        // BareButtonStyle suppresses tvOS' default thick white focus halo; the avatar overlay draws our tint (or green-when-current) ring instead.
        .buttonStyle(BareButtonStyle())
        .focused($isFocused)
    }

    private var avatar: some View {
        ProfileAvatar(
            name: user.name, url: profileImageURL, diameter: diameter,
            font: .system(size: 52, weight: .semibold, design: .rounded)
        )
        .overlay(
            // Green idle ring on the active profile; suppressed when the focus ring takes over.
            Circle()
                .strokeBorder(.green, lineWidth: 4)
                .padding(-3)
                .opacity(isCurrent && !isFocused ? 0.85 : 0)
        )
        .overlay(
            // Not `.focusStroke`: padded outward, so it rings the avatar rather than sitting on its
            // edge. A circle offset outward is still a circle, so there is no radius to keep in step.
            Circle()
                .strokeBorder(FocusStroke.style, lineWidth: FocusStroke.width)
                .padding(-FocusStroke.width)
                .opacity(isFocused ? 1 : 0)
        )
        .overlay(alignment: .bottomTrailing) {
            if isCurrent {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 36, weight: .bold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .green)
                    .background(Circle().fill(.black.opacity(0.6)).blur(radius: 4))
                    .offset(x: 4, y: 4)
            }
        }
        .focusResponse(.card, isFocused: isFocused)
    }

    private var profileImageURL: URL? {
        // Against the card's own server: switchServer returns before it writes jellyfinClient.baseURL
        // when the target has no token slot on this device, which is exactly when this picker opens,
        // so the active client can still be pointing at the previous server (upstream #119).
        dependencies.profileAvatarURL(userID: user.id, tag: user.imageTag, baseURL: dependencies.preferredURL(for: server))
    }
}

/// iOS: centred while it fits, scrollable once it does not. The picker is a fixed column, and in phone
/// landscape it is taller than the screen, so it was clipped at the top and the bottom.
private struct ScrollsWhenTooTall: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        GeometryReader { geo in
            ScrollView(.vertical) {
                content.frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        #else
        content
        #endif
    }
}

private extension View {
    func scrollsWhenTooTall() -> some View { modifier(ScrollsWhenTooTall()) }
}
