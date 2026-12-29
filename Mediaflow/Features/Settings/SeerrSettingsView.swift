import SwiftUI
import UserNotifications

struct SeerrSettingsView: View {
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies

    @State private var serverAddressText: String = ""
    @State private var isDiscovering = false
    @State private var discoveredServer: SeerrServer?
    @State private var serverVersion: String?
    @State private var serverSettings: SeerrPublicSettings?
    @State private var discoveryError: String?
    @State private var managedAddress: (profile: ProfileRef, url: URL)?

    @State private var useJellyfinCredentials = true
    @State private var usernameText: String = ""
    @State private var passwordText: String = ""
    @State private var cachedJellyfinPassword: String?
    @State private var isLoggingIn = false
    @State private var loginError: String?

    @State private var showSuccess = false

    #if os(iOS) || os(tvOS)
    @State private var showEditURLs = false
    #endif
    #if os(tvOS)
    private enum ConnectionFocus: Hashable { case address, username, password, signIn }
    @FocusState private var connectionFocus: ConnectionFocus?

    private var initialConnectionFocus: ConnectionFocus? {
        guard !appState.isSeerrConnected else { return nil }
        if discoveredServer == nil { return .address }
        if !isUsernameHidden && !usesJellyfinProfile { return .username }
        return isPasswordHidden ? .signIn : .password
    }
    #endif

    var body: some View {
        ZStack {
            content
                .animation(.easeInOut(duration: 0.3), value: discoveredServer)
                .animation(.easeInOut(duration: 0.3), value: appState.isSeerrConnected)

            if showSuccess {
                successOverlay
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: showSuccess)
        .hidesShellTabBar()
        // Inline header only; floating tvOS nav-title sits behind scrolling content. Matches PlaybackSettingsView.
        .hidesNavigationBarChrome()
        .onAppear(perform: bootstrap)
        .task(id: appState.profileKey) { await fillManagedAddress() }
        #if os(iOS) || os(tvOS)
        .menuPresentation(isPresented: $showEditURLs, panel: .plain) {
            if let server = appState.activeSeerrServer {
                DualURLEditSheet(
                    title: "multiServer.urls.title",
                    internalPlaceholder: "multiServer.urls.internal.placeholder.seerr",
                    externalPlaceholder: "multiServer.urls.external.placeholder.seerr",
                    initialInternalURL: server.internalURL,
                    initialExternalURL: server.externalURL,
                    resolve: ServerAddressResolution.seerr(dependencies.seerrServerDiscoveryService),
                    onSave: { internalURL, externalURL in
                        try? dependencies.updateSeerrServerURLs(
                            internalURL: internalURL,
                            externalURL: externalURL
                        )
                    }
                )
            }
        }
        #endif
    }

    @ViewBuilder
    private var content: some View {
        #if os(iOS)
        MobileSettingsForm(title: "settings.seerr.title") {
            if appState.isSeerrConnected {
                Section {
                    connectedProfile.mobileSettingsRow()
                    myRequestsToggle
                    if appState.activeSeerrUser?.isAdmin == true {
                        notificationsToggle
                    }
                }
                Section {
                    Button("multiServer.urls.edit", systemImage: "link.badge.plus") { showEditURLs = true }
                        .mobileSettingsRow()
                    Button("settings.seerr.logout", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                        Task { await logout() }
                    }
                    .mobileSettingsRow()
                }
            } else {
                Section {
                    if let server = discoveredServer {
                        discoveredServerCard(server: server).mobileSettingsRow()
                    } else {
                        serverAddressField.mobileSettingsRow()
                        if let jellyfinHost = appState.activeServer?.url.host {
                            Button("settings.seerr.useJellyfinIP", systemImage: "arrow.triangle.2.circlepath") {
                                serverAddressText = jellyfinHost
                            }
                            .mobileSettingsRow()
                        }
                        if let discoveryError {
                            Text(discoveryError).font(.footnote).foregroundStyle(.red).mobileSettingsRow()
                        }
                        Button {
                            Task { await discover() }
                        } label: {
                            if isDiscovering { ProgressView() } else { Text("settings.seerr.connect") }
                        }
                        .disabled(isDiscovering || !isAddressValid)
                        .mobileSettingsRow()
                    }
                } header: {
                    Text("settings.seerr.section.server").textCase(nil)
                }
                if discoveredServer != nil {
                    Section {
                        if hasJellyfinUser && acceptsJellyfinLogin {
                            SettingsToggleRow(icon: "person.crop.circle", title: "settings.seerr.useJellyfin",
                                              subtitle: "settings.seerr.useJellyfin.subtitle",
                                              value: Binding(get: { useJellyfinCredentials }, set: setJellyfinCredentials))
                        }
                        if !isUsernameHidden { usernameField.mobileSettingsRow() }
                        if isPasswordHidden {
                            passwordCachedNote.mobileSettingsRow()
                        } else {
                            if usesJellyfinProfile && cachedJellyfinPassword == nil {
                                passwordNeededNote.mobileSettingsRow()
                            }
                            passwordField.mobileSettingsRow()
                        }
                        if let loginError {
                            Text(loginError).font(.footnote).foregroundStyle(.red).mobileSettingsRow()
                        }
                        Button {
                            Task { await login() }
                        } label: {
                            if isLoggingIn { ProgressView() } else { Text("settings.seerr.login") }
                        }
                        .disabled(isLoggingIn || !canSubmit)
                        .mobileSettingsRow()
                    } header: {
                        Text("settings.seerr.section.credentials").textCase(nil)
                    }
                }
            }
        }
        #elseif os(tvOS)
        TVSettingsPage(title: Text("settings.seerr.title")) {
            if appState.isSeerrConnected {
                TVSettingsGroup {
                    connectedProfile.padding(22)
                    myRequestsToggle
                }
                VStack(spacing: 12) {
                    Button("multiServer.urls.edit", systemImage: "link.badge.plus") { showEditURLs = true }
                    Button("settings.seerr.logout", systemImage: "rectangle.portrait.and.arrow.right") {
                        Task { await logout() }
                    }
                }
                .buttonStyle(TVSettingsActionStyle())
            } else {
                TVSettingsGroup("settings.seerr.section.server") {
                    if let discoveredServer {
                        discoveredServerCard(server: discoveredServer)
                    } else {
                        serverEntry.padding(22)
                    }
                }
                .focusSection()
                if discoveredServer != nil {
                    TVSettingsGroup("settings.seerr.section.credentials") {
                        if hasJellyfinUser && acceptsJellyfinLogin {
                            SettingsToggleRow(icon: "person.crop.circle", title: "settings.seerr.useJellyfin",
                                              subtitle: "settings.seerr.useJellyfin.subtitle",
                                              value: Binding(get: { useJellyfinCredentials }, set: setJellyfinCredentials))
                        }
                        credentialFields.padding(22)
                    }
                    .focusSection()
                }
            }
        }
        .defaultFocus($connectionFocus, initialConnectionFocus)
        .onChange(of: discoveredServer, initial: true) { _, _ in
            if let initialConnectionFocus { connectionFocus = initialConnectionFocus }
        }
        #else
        ScrollView {
            VStack(spacing: 32) {
                Text("settings.seerr.title")
                    .font(.largeTitle)
                    .fontWeight(.bold)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 8)

                if appState.isSeerrConnected {
                    connectedState
                } else {
                    serverSection
                    if discoveredServer != nil {
                        credentialsSection
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
            }
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
            .screenContentInset()
        }        #endif
    }

    // MARK: - Server Section

    private var serverSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("settings.seerr.section.server")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let server = discoveredServer {
                discoveredServerCard(server: server)
            } else {
                serverEntry
            }
        }
    }

    private var serverAddressField: some View {
        TextField(
            String(localized: "settings.seerr.serverAddress.placeholder",
                   defaultValue: "IP or URL"),
            text: $serverAddressText
        )
        .textContentType(.URL)
        .verbatimTextEntry(.url)
        #if os(tvOS)
        .focused($connectionFocus, equals: .address)
        .submitLabel(.go)
        .onSubmit {
            guard isAddressValid, !isDiscovering else { return }
            Task { await discover() }
        }
        #endif
    }

    private var serverEntry: some View {
        VStack(spacing: 12) {
            serverAddressField

            if let jellyfinHost = appState.activeServer?.url.host {
                Button {
                    serverAddressText = jellyfinHost
                } label: {
                    Label("settings.seerr.useJellyfinIP", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }
                // foregroundStyle doesn't override the bordered style's tint into the icon; a custom buttonStyle is needed.
                .buttonStyle(SettingsTileButtonStyle())
            }

            if let discoveryError {
                Text(discoveryError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button {
                Task { await discover() }
            } label: {
                if isDiscovering {
                    ProgressView()
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                } else {
                    Text("settings.seerr.connect")
                        .font(.body)
                        .fontWeight(.medium)
                        .padding(.horizontal, 32)
                        .padding(.vertical, 12)
                }
            }
            // Primary action of the step: prominent so it is not lost against the backdrop.
            #if os(tvOS)
            .buttonStyle(TVSettingsActionStyle())
            #else
            .buttonStyle(SettingsTileButtonStyle(isProminent: true))
            #endif
            .disabled(isDiscovering || !isAddressValid)
        }
    }

    private func discoveredServerCard(server: SeerrServer) -> some View {
        HStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title2)
                .foregroundStyle(Color.Theme.success)

            VStack(alignment: .leading, spacing: 2) {
                Text(server.url.host ?? server.url.absoluteString)
                    .font(.body)
                    .fontWeight(.medium)
                if let serverVersion {
                    Text(verbatim: "v\(serverVersion)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button {
                discoveredServer = nil
                serverVersion = nil
                serverSettings = nil
                loginError = nil
                passwordText = ""
            } label: {
                Text("settings.seerr.changeServer")
                    .font(.caption)
                    #if !os(iOS)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    #endif
            }
            #if os(iOS)
            .buttonStyle(.borderless)
            #else
            .buttonStyle(SettingsTileButtonStyle())
            #endif
        }
        #if !os(iOS)
        .padding(20)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(.white.opacity(0.05))
        )
        #endif
    }

    // MARK: - Credentials Section

    private var credentialsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("settings.seerr.section.credentials")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)

            if hasJellyfinUser && acceptsJellyfinLogin {
                jellyfinToggle
            }

            credentialFields
        }
    }

    private var credentialFields: some View {
        VStack(spacing: 12) {
            if !isUsernameHidden {
                usernameField
            }
            if isPasswordHidden {
                passwordCachedNote
            } else {
                if usesJellyfinProfile && cachedJellyfinPassword == nil {
                    passwordNeededNote
                }
                passwordField
            }
            if let loginError {
                Text(loginError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button {
                Task { await login() }
            } label: {
                if isLoggingIn {
                    ProgressView()
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                } else {
                    Text("settings.seerr.login")
                        .font(.body)
                        .fontWeight(.semibold)
                        .padding(.horizontal, 32)
                        .padding(.vertical, 12)
                }
            }
            #if os(tvOS)
            .focused($connectionFocus, equals: .signIn)
            .buttonStyle(TVSettingsActionStyle())
            #else
            .buttonStyle(SettingsTileButtonStyle(isProminent: true))
            #endif
            .disabled(isLoggingIn || !canSubmit)
        }
    }

    private var usernameField: some View {
        TextField(
            usesJellyfinProfile
                ? String(localized: "auth.login.username", defaultValue: "Username")
                : String(localized: "settings.seerr.usernameOrEmail", defaultValue: "Username or email"),
            text: $usernameText
        )
        .verbatimTextEntry()
        #if os(tvOS)
        .focused($connectionFocus, equals: .username)
        #endif
        .disabled(usesJellyfinProfile)
        .opacity(usesJellyfinProfile ? 0.6 : 1.0)
    }

    private var passwordField: some View {
        SecureField(
            String(localized: "auth.login.password", defaultValue: "Password"),
            text: $passwordText
        )
        #if os(tvOS)
        .focused($connectionFocus, equals: .password)
        .submitLabel(.go)
        .onSubmit {
            guard canSubmit, !isLoggingIn else { return }
            Task { await login() }
        }
        #endif
    }

    private var jellyfinToggle: some View {
        Button {
            setJellyfinCredentials(!useJellyfinCredentials)
        } label: {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("settings.seerr.useJellyfin")
                        .font(.body)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("settings.seerr.useJellyfin.subtitle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Text(useJellyfinCredentials ? "common.on" : "common.off")
                    .font(.body)
                    .fontWeight(.semibold)
                    .foregroundStyle(useJellyfinCredentials ? Color.Theme.success : Color.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(useJellyfinCredentials ? Color.Theme.success.opacity(0.15) : Color.Theme.restFill)
                    )
            }
            .padding(20)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(.white.opacity(0.05))
            )
        }
        // GhostTileButtonStyle adds only the focus stroke+lift, preserving the tile; .plain would tint the label + draw the white halo.
        .buttonStyle(GhostTileButtonStyle())
    }

    private func setJellyfinCredentials(_ useJellyfin: Bool) {
        useJellyfinCredentials = useJellyfin
        if useJellyfin, let jfName = appState.activeUser?.name {
            usernameText = jfName
        }
        passwordText = ""
        loginError = nil
    }

    private var passwordCachedNote: some View {
        Label {
            Text("settings.seerr.passwordCached")
                .font(.caption)
        } icon: {
            Image(systemName: "lock.shield.fill")
                .foregroundStyle(Color.Theme.success)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.Theme.success.opacity(0.08))
        )
    }

    /// Shown whenever the toggle is on but no password is cached. The app does not record how the
    /// user signed in, so this states the fact rather than guessing a cause (it used to blame Quick
    /// Connect, which was wrong for anyone whose password a profile switch had dropped).
    private var passwordNeededNote: some View {
        Label {
            Text("settings.seerr.passwordNeededNote")
                .font(.caption)
                .foregroundStyle(.secondary)
        } icon: {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.Theme.restFillFaint)
        )
    }

    // MARK: - Connected State

    private var connectedProfile: some View {
        HStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title2)
                .foregroundStyle(Color.Theme.success)

            VStack(alignment: .leading, spacing: 4) {
                Text(appState.activeSeerrUser?.resolvedDisplayName ?? "")
                    .font(.body)
                    .fontWeight(.medium)
                Text(appState.activeSeerrServer?.url.host ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
    }

    #if !os(iOS)
    private var connectedState: some View {
        VStack(spacing: 20) {
            connectedProfile
            .padding(20)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(.white.opacity(0.05))
            )

            myRequestsToggle



            Button {
                Task { await logout() }
            } label: {
                Label("settings.seerr.logout", systemImage: "rectangle.portrait.and.arrow.right")
                    .font(.body)
                    .fontWeight(.medium)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
            }
            .buttonStyle(SettingsTileButtonStyle())
        }
    }
    #endif

    #if os(iOS)
    @State private var notifyDenied = false

    /// Setter kicks off the async permission flow and does NOT persist until granted, so the row only
    /// flips to On once iOS grants permission (and stays Off on denial).
    private var notifyBinding: Binding<Bool> {
        Binding(
            get: { dependencies.seerrNotificationPreferences.notifyPendingRequests },
            set: { newValue in Task { await setNotifications(newValue) } }
        )
    }

    private var notificationsToggle: some View {
        Group {
            SettingsToggleRow(icon: "bell.badge", title: "catalog.notify.toggle.title",
                              subtitle: "catalog.notify.toggle.subtitle", value: notifyBinding)
            if notifyDenied {
                Text("catalog.notify.denied.hint")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .mobileSettingsRow()
            }
        }
    }

    private func setNotifications(_ enabled: Bool) async {
        let prefs = dependencies.seerrNotificationPreferences
        if enabled {
            let granted = await PendingRequestsNotifier.requestAuthorization()
            guard granted else {
                notifyDenied = true
                prefs.notifyPendingRequests = false
                return
            }
            notifyDenied = false
            prefs.notifyPendingRequests = true
            MediaflowBackgroundRefresh.schedule(dependencies)
            await dependencies.pendingRequestsMonitor.refresh()
            let count = dependencies.pendingRequestsMonitor.pendingApprovalCount ?? 0
            // Baseline so enabling never retro-notifies about already-pending requests; only future rises fire.
            if let serverID = dependencies.activeServer?.id, let userID = dependencies.activeUserID {
                prefs.setLastSeenPendingCount(count, jellyfinServerID: serverID, jellyfinUserID: userID)
            }
            await dependencies.syncAppIconBadge()
        } else {
            prefs.notifyPendingRequests = false
            MediaflowBackgroundRefresh.schedule(dependencies)
            await dependencies.syncAppIconBadge()
        }
    }
    #endif

    @State private var myRequestsDenied = false

    /// Per profile; the setter also refreshes so switching on records a fresh baseline right away.
    private var myRequestsBinding: Binding<Bool> {
        Binding(
            get: {
                guard let scope = dependencies.myRequestsScope else { return true }
                return dependencies.seerrNotificationPreferences.notifyMyRequests(scope: scope)
            },
            set: { enabled in
                dependencies.myRequestsWatcher.setEnabled(enabled)
                Task {
                    if enabled { await dependencies.myRequestsWatcher.refresh() }
                    await dependencies.syncAppIconBadge()
                }
            }
        )
    }

    private var myRequestsToggle: some View {
        Group {
        #if os(iOS)
            SettingsToggleRow(icon: "bell", title: "catalog.premiere.notifications",
                              subtitle: "catalog.premiere.notificationsHint", value: myRequestsBinding)
            if myRequestsDenied {
                Text("catalog.notify.mine.denied.hint")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .mobileSettingsRow()
            }
        #else
        #if os(tvOS)
        SettingsToggleRow(icon: "bell", title: "catalog.premiere.notifications",
                          subtitle: "catalog.premiere.notificationsHint", value: myRequestsBinding)
        #else
        SettingsToggleRow(icon: "bell", title: "catalog.notify.mine.toggle.title",
                          subtitle: "catalog.notify.mine.toggle.subtitle", value: myRequestsBinding)
        #endif
        if myRequestsDenied {
            Text("catalog.notify.mine.denied.hint")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        #endif
        }
        .task {
            myRequestsDenied = await MyRequestsNotifier.authorizationStatus() == .denied
        }
    }

    private var successOverlay: some View {
        VStack(spacing: 24) {
            Spacer()
            CheckmarkAnimation()
            Text("settings.seerr.success")
                .font(.title3)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.Theme.scrimHeavy)
    }

    // MARK: - Derived

    private var isAddressValid: Bool {
        !serverAddressText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var hasJellyfinUser: Bool {
        appState.activeUser != nil
    }

    /// A Plex-backed Seerr answers /auth/jellyfin with HTTP 500, so its sign-in takes typed credentials only (upstream #214).
    private var acceptsJellyfinLogin: Bool {
        serverSettings?.acceptsJellyfinLogin ?? true
    }

    private var usesJellyfinProfile: Bool {
        useJellyfinCredentials && hasJellyfinUser && acceptsJellyfinLogin
    }

    private var isUsernameHidden: Bool {
        usesJellyfinProfile
    }

    private var isPasswordHidden: Bool {
        usesJellyfinProfile && cachedJellyfinPassword != nil
    }

    private var canSubmit: Bool {
        guard !isLoggingIn else { return false }
        if usernameText.trimmingCharacters(in: .whitespaces).isEmpty { return false }
        if isPasswordHidden { return true }
        return !passwordText.isEmpty
    }

    // MARK: - Actions

    private func bootstrap() {
        if let jfName = appState.activeUser?.name, usernameText.isEmpty {
            usernameText = jfName
        }
        cachedJellyfinPassword = dependencies.loadJellyfinPassword()
    }

    private func fillManagedAddress() async {
        guard !appState.isSeerrConnected, !isDiscovering, serverAddressText.isEmpty,
              let profile = dependencies.activeProfileRef(),
              let url = await dependencies.configuredSeerrURL(for: profile),
              !Task.isCancelled, dependencies.isActiveProfile(profile),
              !appState.isSeerrConnected, !isDiscovering, serverAddressText.isEmpty
        else { return }
        managedAddress = (profile, url)
        serverAddressText = url.absoluteString
    }

    private func discover() async {
        let input = serverAddressText.trimmingCharacters(in: .whitespaces)
        guard !input.isEmpty else { return }

        isDiscovering = true
        discoveryError = nil
        defer { isDiscovering = false }

        let result = await dependencies.seerrServerDiscoveryService.discoverServer(input: input)

        switch result {
        case .success(let url, let info):
            let server = SeerrServer(url: url)
            dependencies.seerrClient.baseURL = url
            dependencies.seerrClient.serverID = server.id
            serverSettings = try? await dependencies.seerrAuthService.publicSettings()
            if serverSettings?.acceptsJellyfinLogin == false, usernameText == appState.activeUser?.name {
                usernameText = ""
            }
            discoveredServer = server
            serverVersion = info.version
        case .failure(let error):
            discoveryError = ErrorText.user(for: error)
        }
    }

    private func login() async {
        guard let server = discoveredServer else { return }
        // The profile this sign-in is for, before any await: a switch while it runs must not move
        // the cookie or the connected state to the next profile (audit SYNC-204).
        let profile = dependencies.activeProfileRef()
        let jellyfinUserID = appState.activeUser?.id
        let jellyfinServerID = appState.activeServer?.id
        let manualSignIn = dependencies.beginManualSeerrSignIn(for: profile)
        let approvedURL = managedAddress.flatMap { advertised in
            usesJellyfinProfile && profile == advertised.profile
                && ManagedSeerrConfiguration.validatedURL(server.url.absoluteString) == advertised.url
                ? advertised.url : nil
        }

        isLoggingIn = true
        loginError = nil
        defer {
            isLoggingIn = false
            dependencies.endManualSeerrSignIn(manualSignIn)
        }

        let username = usernameText.trimmingCharacters(in: .whitespaces)
        let password: String = {
            if isPasswordHidden, let cached = cachedJellyfinPassword {
                return cached
            }
            return passwordText
        }()

        do {
            let auth = dependencies.seerrAuthService
            var user = usesJellyfinProfile
                ? try await auth.loginWithJellyfin(username: username, password: password)
                : try await auth.loginWithTypedCredentials(
                    identifier: username,
                    password: password,
                    settings: serverSettings
                )
            guard dependencies.isActiveProfile(profile) else {
                // The login response replaced the cookie the switch restored for the new profile.
                // Put that profile's own session back instead of leaving it signed out (audit review R-W2-3).
                if let userID = appState.activeUser?.id, let serverID = appState.activeServer?.id,
                   dependencies.restoreSeerrSession(forJellyfinUserID: userID, jellyfinServerID: serverID) != nil {
                    return
                }
                dependencies.seerrClient.sessionCookie = nil
                return
            }
            if approvedURL != nil, let profile,
               !ManagedSeerrConfiguration.matchesJellyfinUser(user, id: profile.userID) {
                throw APIError.unauthorized(message: nil)
            }
            // Tie the Seerr session to the active Jellyfin profile (per-profile cookie) so switchToUser can restore it.
            // What comes back may carry the URL slot this sign-in did not know (upstream #45).
            let connected = try dependencies.saveSeerrSession(
                server: server,
                forJellyfinUserID: jellyfinUserID,
                jellyfinServerID: jellyfinServerID
            )
            if let profile { dependencies.setManagedSeerrPreference(for: profile, url: approvedURL) }

            // The password just typed here is the Jellyfin one, so keep it: this screen is the only
            // one that asks for it again, and without this it would ask on every reconnect.
            if usesJellyfinProfile, !passwordText.isEmpty,
               await dependencies.adoptJellyfinPassword(username: username, password: password) {
                cachedJellyfinPassword = password
            }

            // Discover settings can be stale when the server was edited before sign-in.
            guard dependencies.isActiveProfile(profile) else { return }
            async let settings = try? auth.publicSettings()
            // Seerr's sign-in response omits the personal settings returned by /auth/me.
            if let authenticatedUser = try? await auth.currentUser(), authenticatedUser.id == user.id {
                user.settings = authenticatedUser.settings
            }
            let publicSettings = await settings
            guard dependencies.isActiveProfile(profile) else { return }
            passwordText = ""
            showSuccess = true

            try? await Task.sleep(for: .seconds(1.5))
            guard dependencies.isActiveProfile(profile) else {
                showSuccess = false
                return
            }
            appState.setSeerrConnected(
                server: connected, user: user, publicSettings: publicSettings, for: profile
            )
            dependencies.scheduleRouteResolve()
            showSuccess = false
        } catch {
            guard dependencies.isActiveProfile(profile) else { return }
            // Drop the cookie only, keep baseURL: full clearSeerrSession wipes baseURL -> next attempt fails on invalid URL.
            dependencies.seerrClient.sessionCookie = nil
            loginError = ErrorText.user(for: error)
        }
    }

    private func logout() async {
        let profile = dependencies.activeProfileRef()
        let operation = dependencies.beginManualSeerrSignIn(for: profile)
        defer { dependencies.endManualSeerrSignIn(operation) }
        if let profile { dependencies.setManagedSeerrPreference(for: profile, url: nil) }
        do {
            try await dependencies.seerrAuthService.logout()
        } catch {
            #if DEBUG
            print("[SeerrSettings] remote logout failed (clearing local session anyway): \(error)")
            #endif
        }
        guard dependencies.isActiveProfile(profile) else { return }
        // Also drop the per-profile remembered cookie, else next launch restores the remembered entry and silently reconnects the logged-out account.
        if let userID = appState.activeUser?.id,
           let serverID = appState.activeServer?.id {
            dependencies.forgetRememberedSeerr(
                forJellyfinUserID: userID,
                jellyfinServerID: serverID
            )
        }
        try? dependencies.clearSeerrSession()
        appState.disconnectSeerr()
        discoveredServer = nil
        serverVersion = nil
        serverSettings = nil
        serverAddressText = ""
        passwordText = ""
        await fillManagedAddress()
    }
}
