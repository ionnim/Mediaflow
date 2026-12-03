import SwiftUI

/// Profile-switching for the active Jellyfin server: signed-in user, remembered profiles, launch-picker behavior, default profile.
struct ProfileSettingsView: View {
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass

    @State private var rememberedUsers: [RememberedUser] = []
    @State private var navigateToAddProfile = false
    @State private var actionError: String?
    @State private var pendingSignOutEverywhere: RememberedUser?
    /// Sodalite#81: a profile with downloads on this device, waiting for the viewer to confirm.
    @State private var pendingForget: RememberedUser?
    @State private var signOutEverywhereError: String?
    /// Latches the action while the revocation is on its way to the server.
    @State private var isSigningOutEverywhere = false
    /// tvOS doesn't auto-restore focus after nav pop; without this push, Menu escapes the nav stack and quits the app.
    @FocusState private var addProfileButtonFocused: Bool

    private var authPreferences: AuthPreferences {
        dependencies.authPreferences
    }

    var body: some View {
        content
        .hidesNavigationBarChrome()
        .navigationDestination(isPresented: $navigateToAddProfile) {
            if let server = appState.activeServer {
                // UserPickerView shows public profiles with avatars, or falls back to manual sign-in if the list is disabled.
                UserPickerView(server: server)
                    .themedNavigationDestination()
            }
        }
        .alert(
            String(localized: "profile.switch.failed.title",
                   defaultValue: "Couldn't switch profile"),
            isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            ),
            presenting: actionError
        ) { _ in
            Button(String(localized: "common.ok", defaultValue: "OK")) {
                actionError = nil
            }
        } message: { message in
            Text(message)
        }
        .alert(
            signOutEverywhereTitle,
            isPresented: Binding(
                get: { pendingSignOutEverywhere != nil },
                set: { if !$0 { pendingSignOutEverywhere = nil } }
            ),
            presenting: pendingSignOutEverywhere
        ) { user in
            Button(String(localized: "profile.signOutEverywhere.action",
                          defaultValue: "Sign out on all devices"),
                   role: .destructive) {
                signOutEverywhere(user)
            }
            Button("common.cancel", role: .cancel) {}
        } message: { user in
            Text(verbatim: dependencies.messageWithDownloadWarning(String(
                localized: "profile.signOutEverywhere.confirm.message",
                defaultValue: "The profile is signed out on every Apple TV, iPhone and iPad that shares it and has to sign in again there."
            ), scope: .profile(serverID: user.serverID, userID: user.id)))
        }
        .alert(
            String(localized: "profile.signOutEverywhere.failed.title",
                   defaultValue: "Couldn't sign out on all devices"),
            isPresented: Binding(
                get: { signOutEverywhereError != nil },
                set: { if !$0 { signOutEverywhereError = nil } }
            ),
            presenting: signOutEverywhereError
        ) { _ in
            Button(String(localized: "common.ok", defaultValue: "OK")) {
                signOutEverywhereError = nil
            }
        } message: { message in
            Text(message)
        }
        .confirmsForgettingDownloads($pendingForget, message: { user in
            dependencies.messageWithDownloadWarning(
                "", scope: .profile(serverID: user.serverID, userID: user.id))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }, perform: { user in
            user.id == appState.activeUser?.id ? commitSignOut() : commitForget(user)
        })
        .onAppear(perform: refresh)
        // Hold the cards against the server's own user table, so a profile deleted on the server
        // stops being offered here (Sodalite#90).
        .task {
            let reconcile = await dependencies.reconcileRememberedProfiles()
            guard reconcile.dropped > 0 else { return }
            refresh()
            // The profile the pass dropped can be the one this screen is signed in as; the session
            // ended with it, so hand routing back to AppRouter's picker (Sodalite#90).
            if reconcile.endedActiveSession {
                dependencies.requestSessionReroute()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .loginDidComplete)) { _ in
            // LoginView flipped activeUser; pop the add-profile stack back so the active card updates.
            navigateToAddProfile = false
            refresh()
            // tvOS doesn't auto-restore focus after nav pop; without this push, Menu escapes the nav stack and quits the app.
            deferOnMain(by: 0.3) {
                addProfileButtonFocused = true
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        #if os(iOS)
        mobileContent
        #else
        ScrollView {
            VStack(spacing: 40) {
                Text(String(localized: "settings.profile.title", defaultValue: "Profile"))
                    .font(.largeTitle.bold())
                    .frame(maxWidth: .infinity)
                profilesGrid
                addProfileButton
                launchBehaviorSection
            }
            .screenContentInset()
            .frame(maxWidth: 900)
            .frame(maxWidth: .infinity)
        }
        #endif
    }

    #if os(iOS)
    private var mobileContent: some View {
        Form {
            VStack(spacing: 16) {
                if let user = appState.activeUser {
                    ProfileAvatar(name: user.name, url: dependencies.activeProfileAvatarURL(
                        userID: user.id, tag: user.primaryImageTag), diameter: 64, font: .title2.bold(),
                        fill: AnyShapeStyle(.primary.opacity(0.10)))
                        .accessibilityHidden(true)
                }
                Text("settings.mobile.profile.manage")
                    .font(.largeTitle.bold())
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            if let server = appState.activeServer {
                if !rememberedUsers.isEmpty {
                    Section {
                        ForEach(mobileProfiles) { user in
                            profileCard(user, server: server, presentation: .settingsRow)
                                .listRowBackground(MobileSettingsAppearance.panel)
                        }
                    } footer: {
                        Text("settings.profile.switchTo.hint")
                    }
                }
                Section {
                    Button("profile.addAnother", systemImage: "plus.circle") { navigateToAddProfile = true }
                        .listRowBackground(MobileSettingsAppearance.panel)
                }
            }

            mobileLaunchSettings
        }
        .mobileSettingsForm()
        .navigationBarTitleDisplayMode(.inline)
    }

    private var mobileProfiles: [RememberedUser] {
        let currentID = appState.activeUser?.id
        return rememberedUsers.filter { $0.id == currentID } + rememberedUsers.filter { $0.id != currentID }
    }

    @ViewBuilder
    private var mobileLaunchSettings: some View {
        let auth = authPreferences
        Section {
            Picker("settings.profile.launch.title", selection: Bindable(auth).launchBehavior) {
                ForEach(AuthPreferences.LaunchBehavior.allCases, id: \.self) { choice in
                    Text(verbatim: choice.label).tag(choice)
                }
            }
            .pickerStyle(.menu)
            .listRowBackground(MobileSettingsAppearance.panel)

            if auth.launchBehavior == .showPicker {
                Picker("settings.profile.reprompt.title", selection: Bindable(auth).profileReprompt) {
                    ForEach(AuthPreferences.ProfileRepromptInterval.allCases, id: \.self) { choice in
                        Text(verbatim: choice.label).tag(choice)
                    }
                }
                .pickerStyle(.menu)
                .listRowBackground(MobileSettingsAppearance.panel)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: auth.launchBehavior.detail)
                if auth.launchBehavior == .showPicker { Text("settings.profile.reprompt.detail") }
            }
        }

        if auth.launchBehavior == .useDefault, let serverID = appState.activeServer?.id, !rememberedUsers.isEmpty {
            Section {
                ForEach(rememberedUsers) { user in
                    let isDefault = defaultUserID == user.id
                    Button {
                        auth.setDefaultUserID(user.id, serverID: serverID)
                    } label: {
                        HStack {
                            Text(verbatim: user.name)
                            Spacer(minLength: 0)
                            if isDefault { Image(systemName: "checkmark") }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isDefault ? .isSelected : [])
                    .listRowBackground(MobileSettingsAppearance.panel)
                }
            } header: {
                Text("settings.profile.default.title").textCase(nil)
            }
        }
    }
    #else

    /// All remembered profiles side-by-side with a check-badge on the active one.
    @ViewBuilder
    private var profilesGrid: some View {
        if !rememberedUsers.isEmpty, let server = appState.activeServer {
            VStack(spacing: 16) {
                Text(String(
                    localized: "settings.profile.switchTo.hint",
                    defaultValue: "Tap to switch without signing in again. Long-press to remove."
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .multilineTextAlignment(.center)

                let maxCols = hSizeClass == .compact ? 2 : 4
                let columnCount = max(1, min(rememberedUsers.count, maxCols))
                let m = LayoutMetrics.current(hSizeClass)
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    LazyVGrid(
                        columns: Array(
                            repeating: GridItem(.fixed(m.profileCardSize.width), spacing: 28),
                            count: columnCount
                        ),
                        spacing: 32
                    ) {
                        ForEach(rememberedUsers) { user in
                            profileCard(user, server: server)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .focusSectionCompat()
            }
        }
    }

    // MARK: - Add another

    @ViewBuilder
    private var addProfileButton: some View {
        if appState.activeServer != nil {
            Button {
                navigateToAddProfile = true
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
            // Default tvOS bordered style tints the label invisible; SettingsTileButtonStyle uses white-opacity fill.
            .buttonStyle(SettingsTileButtonStyle())
            .focused($addProfileButtonFocused)
        }
    }

    // MARK: - Launch behavior

    private var launchBehaviorSection: some View {
        VStack(spacing: 20) {
            Text(String(
                localized: "settings.profile.launch.title",
                defaultValue: "On app launch"
            ))
            .font(.headline)
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: 12) {
                ForEach(AuthPreferences.LaunchBehavior.allCases, id: \.self) { choice in
                    Button {
                        authPreferences.launchBehavior = choice
                    } label: {
                        HStack(spacing: 16) {
                            Image(systemName: authPreferences.launchBehavior == choice
                                  ? "largecircle.fill.circle"
                                  : "circle")
                                .foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(choice.label)
                                    .font(.body)
                                    .fontWeight(.medium)
                                Text(choice.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(20)
                    }
                    .buttonStyle(SettingsTileButtonStyle())
                    .accessibilityAddTraits(authPreferences.launchBehavior == choice ? .isSelected : [])
                }
            }

            if authPreferences.launchBehavior == .useDefault {
                defaultProfilePicker
            }

            if authPreferences.launchBehavior == .showPicker {
                repromptPicker
            }
        }
        .padding(.top, 12)
    }

    @ViewBuilder
    private var defaultProfilePicker: some View {
        VStack(spacing: 12) {
            Text(String(
                localized: "settings.profile.default.title",
                defaultValue: "Default profile"
            ))
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 12)

            VStack(spacing: 8) {
                ForEach(rememberedUsers) { user in
                    Button {
                        if let serverID = appState.activeServer?.id {
                            authPreferences.setDefaultUserID(user.id, serverID: serverID)
                        }
                    } label: {
                        HStack(spacing: 16) {
                            Image(systemName: defaultUserID == user.id
                                  ? "largecircle.fill.circle"
                                  : "circle")
                                .foregroundStyle(.tint)
                            Text(user.name)
                                .font(.body)
                            Spacer()
                        }
                        .padding(16)
                    }
                    .buttonStyle(SettingsTileButtonStyle())
                    .accessibilityAddTraits(defaultUserID == user.id ? .isSelected : [])
                }
            }
        }
    }

    @ViewBuilder
    private var repromptPicker: some View {
        VStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(
                    localized: "settings.profile.reprompt.title",
                    defaultValue: "Show the picker again"
                ))
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(String(
                    localized: "settings.profile.reprompt.detail",
                    defaultValue: "Ask who's watching when the app comes back after time in the background."
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.top, 12)

            VStack(spacing: 8) {
                ForEach(AuthPreferences.ProfileRepromptInterval.allCases, id: \.self) { choice in
                    Button {
                        authPreferences.profileReprompt = choice
                    } label: {
                        HStack(spacing: 16) {
                            Image(systemName: authPreferences.profileReprompt == choice
                                  ? "largecircle.fill.circle"
                                  : "circle")
                                .foregroundStyle(.tint)
                            Text(choice.label)
                                .font(.body)
                            Spacer()
                        }
                        .padding(16)
                    }
                    .buttonStyle(SettingsTileButtonStyle())
                    .accessibilityAddTraits(authPreferences.profileReprompt == choice ? .isSelected : [])
                }
            }
        }
    }
    #endif

    /// Pinned default profile of the active server (the pin is per server).
    private var defaultUserID: String? {
        guard let serverID = appState.activeServer?.id else { return nil }
        return authPreferences.defaultUserID(serverID: serverID)
    }

    private func profileCard(_ user: RememberedUser, server: JellyfinServer,
                             presentation: RememberedProfileCard.Presentation = .tile) -> some View {
        let isCurrent = user.id == appState.activeUser?.id
        return RememberedProfileCard(
            user: user, server: server, isCurrent: isCurrent,
            removal: isCurrent ? .signOut : .forget,
            onSelect: {
                if !isCurrent { switchTo(user, server: server) }
            },
            onLongPress: {
                if isCurrent { signOutCurrent(user) } else { forget(user) }
            },
            onSignOutEverywhere: {
                guard !isSigningOutEverywhere else { return }
                pendingSignOutEverywhere = user
            },
            presentation: presentation
        )
    }

    // MARK: - Actions

    private func refresh() {
        guard let server = appState.activeServer else {
            rememberedUsers = []
            return
        }
        rememberedUsers = dependencies.listRememberedUsers(serverID: server.id)
    }

    private func switchTo(_ user: RememberedUser, server: JellyfinServer) {
        // An entry-locked target costs the PIN here too, which is the whole point of the role.
        guard dependencies.parentalGateRequired(forActivatingUserID: user.id,
                                                serverID: server.id) else {
            performSwitch(user, server: server)
            return
        }
        let reason = dependencies.parentalGateReason(forActivatingUserID: user.id,
                                                     serverID: server.id)
        Task {
            if await dependencies.parentalGate.challenge(reason: reason) {
                performSwitch(user, server: server)
            }
        }
    }

    private func performSwitch(_ user: RememberedUser, server: JellyfinServer) {
        do {
            try dependencies.activateRememberedProfile(user, on: server)
            refresh()
        } catch {
            actionError = ErrorText.user(for: error)
        }
    }

    private var signOutEverywhereTitle: String {
        String(
            format: String(
                localized: "profile.signOutEverywhere.confirm.title %@",
                defaultValue: "Sign out %@ on all devices?"
            ),
            pendingSignOutEverywhere?.name ?? ""
        )
    }

    /// Behind the same entry gate as forget: this screen already costs the PIN from a protected profile.
    private func signOutEverywhere(_ user: RememberedUser) {
        guard let server = appState.activeServer, !isSigningOutEverywhere else { return }
        isSigningOutEverywhere = true
        Task {
            defer { isSigningOutEverywhere = false }
            do {
                _ = try await dependencies.signOutEverywhere(user, server: server)
                await dependencies.purgeDownloads(.profile(serverID: server.id, userID: user.id))
                refresh()
            } catch is CancellationError {
                return
            } catch {
                signOutEverywhereError = String(
                    localized: "profile.signOutEverywhere.failed.message",
                    defaultValue: "The server did not confirm the sign-out, so nothing was removed. Try again when the server is reachable."
                ) + "\n\n" + ErrorText.user(for: error)
            }
        }
    }

    /// Asks first when the profile has downloads, like every other way of removing one (audit review R-W2-2).
    private func signOutCurrent(_ user: RememberedUser) {
        if DownloadCleanup.usage(.profile(serverID: user.serverID, userID: user.id), store: dependencies.downloadStore).items > 0 {
            pendingForget = user
            return
        }
        commitSignOut()
    }

    private func commitSignOut() {
        Task { await dependencies.signOutOfActiveProfileAndPurgeDownloads() }
    }

    private func forget(_ user: RememberedUser) {
        guard let server = appState.activeServer else { return }
        if DownloadCleanup.usage(.profile(serverID: server.id, userID: user.id), store: dependencies.downloadStore).items > 0 {
            pendingForget = user
            return
        }
        commitForget(user)
    }

    private func commitForget(_ user: RememberedUser) {
        guard let server = appState.activeServer else { return }
        Task {
            do {
                // forgetUser clears a default pin naming this profile itself, so no path can forget to.
                try await dependencies.forgetUserAndPurgeDownloads(id: user.id, serverID: server.id)
                refresh()
            } catch {
                actionError = ErrorText.user(for: error)
            }
        }
    }
}

// MARK: - Launch behavior labels

private extension AuthPreferences.LaunchBehavior {
    var label: String {
        switch self {
        case .showPicker:
            String(localized: "settings.profile.launch.picker",
                   defaultValue: "Show profile picker")
        case .useDefault:
            String(localized: "settings.profile.launch.default",
                   defaultValue: "Use default profile")
        }
    }

    var detail: String {
        switch self {
        case .showPicker:
            String(localized: "settings.profile.launch.picker.detail",
                   defaultValue: "Pick who's watching every time the app opens.")
        case .useDefault:
            String(localized: "settings.profile.launch.default.detail",
                   defaultValue: "Skip the picker and sign in as the default profile automatically.")
        }
    }
}

// MARK: - Reprompt interval labels

private extension AuthPreferences.ProfileRepromptInterval {
    var label: String {
        switch self {
        case .off:
            String(localized: "settings.profile.reprompt.off", defaultValue: "Never")
        case .immediately:
            String(localized: "settings.profile.reprompt.immediately", defaultValue: "Every time")
        case .after30s:
            String(localized: "settings.profile.reprompt.30s", defaultValue: "After 30 seconds")
        case .after1min:
            String(localized: "settings.profile.reprompt.1min", defaultValue: "After 1 minute")
        case .after5min:
            String(localized: "settings.profile.reprompt.5min", defaultValue: "After 5 minutes")
        case .after15min:
            String(localized: "settings.profile.reprompt.15min", defaultValue: "After 15 minutes")
        case .after60min:
            String(localized: "settings.profile.reprompt.60min", defaultValue: "After 1 hour")
        }
    }
}
