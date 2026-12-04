import AetherEngine
import SwiftUI

struct SettingsView: View {
    /// Non-nil only when presented as the iPhone gear sheet; drives the top-trailing close button.
    /// On iPad/tvOS Settings is a tab/sidebar item, so it stays nil and no close button shows.
    var onClose: (() -> Void)? = nil
    #if os(iOS)
    var initialMobilePage: MobileSettingsPage? = nil
    #endif

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies

    @State private var showLogoutConfirm = false
    @State private var showResetConfirm = false
    /// Latches the buttons while the reset runs; deleting the iCloud copy is a round trip.
    @State private var isResetting = false
    /// False while a sub-settings page is pushed over the root, so the gear sheet's swipe-down
    /// cannot throw away the whole stack from three levels deep.
    @State private var isAtRoot = true
    #if os(tvOS)
    @State private var showsQuickConnect = false
    #endif

    var body: some View {
        ThemeNavigationStack {
            #if os(iOS)
            MobileSettingsRoot(onClose: onClose, onLogout: { showLogoutConfirm = true },
                               onReset: { showResetConfirm = true }, isResetting: isResetting,
                               isAtRoot: $isAtRoot, initialPage: initialMobilePage)
            #elseif os(tvOS)
            tvSettingsRoot
            #else
            ScrollView {
                VStack(spacing: 48) {
                    profileHeader
                    settingsList
                    serverInfo
                    logoutButton
                    resetButton
                    aboutFooter
                }
                .screenContentInset()
            }
            .drivesShellBar()
            #endif
        }
        #if os(iOS)
        .tint(.primary)
        .environment(\.usesMobileSettingsAppearance, true)
        .background(MobileSettingsAppearance.background.ignoresSafeArea())
        .interactiveDismissDisabled(onClose != nil && !isAtRoot)
        #endif
        // Both session actions ask first. Log Out reads far milder than it is: it does not just end
        // this session, it drops every server, profile and saved login on the device.
        .alert(
            Text("settings.logout.confirm.title", bundle: .main),
            isPresented: $showLogoutConfirm
        ) {
            Button("settings.logout", role: .destructive) {
                performLogout()
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text(verbatim: dependencies.messageWithDownloadWarning(
                String(localized: "settings.logout.confirm.message"), scope: .everything))
        }
        .alert(
            Text("settings.reset.confirm.title", bundle: .main),
            isPresented: $showResetConfirm
        ) {
            Button("settings.reset.confirm.action", role: .destructive) {
                performReset(deleteCloudCopy: false)
            }
            // Only where there is a copy to delete. Without this the reset holds exactly as long as
            // sync stays off: the zone still describes the same servers.
            if dependencies.cloudSync?.isEnabled == true {
                Button("settings.reset.confirm.actionWithCloud", role: .destructive) {
                    performReset(deleteCloudCopy: true)
                }
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text(verbatim: dependencies.messageWithDownloadWarning(
                String(localized: "settings.reset.confirm.message"), scope: .everything))
        }
        // Settings is the only surface showing server version; refresh on appear so an upgrade since login is picked up.
        .task {
            if let updated = await dependencies.refreshActiveServerVersion() {
                appState.updateActiveServer(updated)
            }
        }
    }

    #if os(tvOS)
    private var tvSettingsRoot: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                HStack {
                    Text("tab.settings")
                        .font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 24)
                    Button("auth.quickConnect.title", systemImage: "qrcode", action: openQuickConnect)
                        .buttonStyle(.glass)
                        .buttonBorderShape(.capsule)
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("tv.settings.quickConnect")
                }
                HStack(spacing: 22) {
                    avatar.frame(width: 76, height: 76)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: appState.activeUser?.name ?? AppBrand.displayName)
                            .font(.headline)
                        if let server = appState.activeServer {
                            Text(verbatim: server.name)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(22)
                .background(Color.primary.opacity(0.06), in: .rect(cornerRadius: 22))
                settingsList
                serverInfo
                HStack(spacing: 20) {
                    logoutButton
                    resetButton
                }
                .environment(\.usesGroupedTVSettingsTiles, false)
                aboutFooter
            }
            .environment(\.usesGroupedTVSettingsTiles, true)
            .frame(maxWidth: 1260)
            .frame(maxWidth: .infinity)
            .screenContentInset()
        }
        .drivesShellBar()
        .navigationDestination(isPresented: $showsQuickConnect) {
            TVQuickConnectAuthorizationView()
                .hidesShellTabBar()
                .themedNavigationDestination()
        }
    }

    private func openQuickConnect() {
        guard dependencies.parentalGateRequiredForSessionAction() else {
            showsQuickConnect = true
            return
        }
        let profile = dependencies.activeProfileRef()
        Task {
            if await dependencies.parentalGate.challenge(reason: .openParentalSettings),
               dependencies.isActiveProfile(profile) {
                showsQuickConnect = true
            }
        }
    }
    #endif

    // MARK: - Profile Header

    private var profileHeader: some View {
        VStack(spacing: 12) {
            avatar
                .frame(width: 120, height: 120)

            Text(appState.activeUser?.name ?? "")
                .font(.title3)
                .fontWeight(.semibold)
                .multilineTextAlignment(.center)

            Text(appState.activeServer?.name ?? "")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    /// Loads from the server when `primaryImageTag` is set, else initials.
    private var avatar: some View {
        ProfileAvatar(
            name: appState.activeUser?.name ?? "",
            url: appState.activeUser.flatMap {
                dependencies.activeProfileAvatarURL(userID: $0.id, tag: $0.primaryImageTag)
            }
        )
    }

    // MARK: - Settings List

    #if os(iOS)
    private static let shelfSettingsTitle: LocalizedStringKey = "settings.mobile.home.title"
    private static let shelfSettingsSubtitle: LocalizedStringKey = "settings.home.customizeSubtitle"
    private static let tabVisibilitySubtitle: LocalizedStringKey = "settings.mobile.tabs.subtitle"
    #else
    private static let shelfSettingsTitle: LocalizedStringKey = "settings.home.customize"
    private static let shelfSettingsSubtitle: LocalizedStringKey = "settings.home.customizeSubtitle"
    private static let tabVisibilitySubtitle: LocalizedStringKey = "settings.tabs.subtitle.order"
    #endif

    private var settingsList: some View {
        #if os(tvOS)
        VStack(alignment: .leading, spacing: 26) {
            tvGroup("settings.section.account") { profileTile }
            tvGroup("settings.mobile.personalization") {
                interfaceTiles
                parentalTile
                if canManageRequests { requestAdministrationTile }
            }
            tvGroup("settings.section.playback") { playbackTiles }
            tvGroup("settings.mobile.services") { servicesTiles }
            tvGroup("settings.mobile.about") { aboutTiles }
            tvGroup("settings.section.troubleshooting") { troubleshootingTiles }
        }
        #else
        VStack(alignment: .leading, spacing: 4) {
            SettingsSectionHeader("settings.section.account", topPadding: 0)
            profileTile
            parentalTile
            servicesTiles
            SettingsSectionHeader("settings.section.playback")
            playbackTiles
            SettingsSectionHeader("settings.section.interface")
            interfaceTiles
            SettingsSectionHeader(verbatim: AppBrand.displayName)
            aboutTiles
            SettingsSectionHeader("settings.section.troubleshooting")
            troubleshootingTiles
        }
        #endif
    }

    #if os(tvOS)
    private func tvGroup<Rows: View>(_ title: LocalizedStringKey, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionHeader(title, topPadding: 0)
                .padding(.leading, 22)
            VStack(spacing: 2, content: rows)
                .background(Color.primary.opacity(0.06), in: .rect(cornerRadius: 22))
                .overlay {
                    RoundedRectangle(cornerRadius: 22)
                        .strokeBorder(Color.primary.opacity(0.08))
                        .allowsHitTesting(false)
                }
        }
    }

    private var canManageRequests: Bool {
        SeerrSurfacePolicy.browsingEnabled(appState: appState, appearance: dependencies.appearancePreferences)
            && appState.activeSeerrUser?.canManageRequests == true
    }

    private var requestAdministrationTile: some View {
        GatedSettingsTile(
            icon: "shield.lefthalf.filled",
            title: "settings.mobile.administration",
            subtitle: "catalog.tab.allRequests",
            reason: .openParentalSettings,
            requiresPIN: { dependencies.parentalGateRequiredForSessionAction() },
            tileTint: .red
        ) {
            RequestAdministrationSettingsView()
        }
    }
    #endif

    private var profileTile: some View {
        GatedSettingsTile(
            icon: "person.2",
            title: "settings.profile.title",
            subtitle: "settings.profile.subtitle",
            reason: .openParentalSettings,
            requiresPIN: { dependencies.parentalGateRequiredForSessionAction() }
        ) {
            ProfileSettingsView()
        }
    }

    private var parentalTile: some View {
        GatedSettingsTile(
            icon: "lock.shield",
            title: "settings.parental.title",
            subtitle: "settings.parental.subtitle",
            reason: .openParentalSettings,
            // The one screen that can switch the whole thing off asks whatever profile is
            // active: with entry locks, "an unlocked adult profile is on screen" is the normal
            // state, so binding this to the active profile leaves the handover case (an adult
            // unlocks, then passes the remote on) open by default.
            requiresPIN: { dependencies.isGuardianPINSet() },
            tileTint: .red
        ) {
            ParentalControlsSettingsView()
        }
    }

    @ViewBuilder
    private var servicesTiles: some View {
        GatedSettingsTile(
            icon: "server.rack",
            title: "multiServer.settings.entry.title",
            subtitle: "multiServer.settings.entry.subtitle",
            reason: .serverManagement,
            requiresPIN: { dependencies.parentalGateRequiredForSessionAction() },
            tileTint: .teal
        ) {
            ServerManagementView()
        }

        GatedSettingsTile(
            icon: "tray.and.arrow.down",
            title: "settings.seerr.title",
            subtitle: seerrSubtitle,
            reason: .openParentalSettings,
            requiresPIN: { dependencies.parentalGateRequiredForSessionAction() },
            tileTint: .orange
        ) {
            SeerrSettingsView()
        }

        GatedSettingsTile(
            icon: "icloud",
            title: "settings.cloudSync.title",
            subtitle: "settings.cloudSync.subtitle",
            reason: .serverManagement,
            requiresPIN: { dependencies.parentalGateRequiredForSessionAction() }
        ) {
            CloudSyncSettingsView()
        }
    }

    @ViewBuilder
    private var playbackTiles: some View {
        SettingsTile(
            icon: "play.circle",
            title: "settings.playback.title",
            subtitle: "settings.playback.subtitle",
            tileTint: .purple
        ) {
            PlaybackSettingsView()
        }

        SettingsTile(
            icon: "captions.bubble",
            title: "player.subtitles",
            subtitle: "settings.playback.section.subtitleStyle",
            tileTint: .cyan
        ) {
            PlaybackSettingsView(subtitlesOnly: true)
        }

        // The Mac player has its own transport, which this screen does not arrange.
        #if !os(macOS)
        SettingsTile(
            icon: "slider.horizontal.below.rectangle",
            title: "settings.playerControls.title",
            subtitle: "settings.playerControls.subtitle",
            tileTint: .purple
        ) {
            PlayerControlsSettingsView()
        }
        #endif

        #if os(iOS)
        SettingsTile(
            icon: "arrow.down.circle",
            title: "settings.downloads.title",
            subtitle: "settings.downloads.subtitle"
        ) {
            DownloadSettingsView()
        }
        #endif
    }

    @ViewBuilder
    private var interfaceTiles: some View {
        SettingsTile(
            icon: "paintpalette",
            title: "settings.appearance.title",
            subtitle: "settings.appearance.subtitle.short",
            tileTint: .orange
        ) {
            AppearanceSettingsView()
        }

        SettingsTile(
            icon: "square.grid.2x2",
            title: Self.shelfSettingsTitle,
            subtitle: Self.shelfSettingsSubtitle
        ) {
            HomeCustomizeView()
        }

        #if os(tvOS)
        SettingsTile(
            icon: "rectangle.stack.fill",
            title: "settings.mobile.library.customize",
            subtitle: "settings.mobile.library.customizeSubtitle"
        ) {
            HomeCustomizeView(librariesOnly: true)
        }
        #endif

        // Gated: hiding the Catalog tab is a parental measure (Sodalite#62), so an unlocked
        // profile must not be able to switch it back on.
        GatedSettingsTile(
            icon: "rectangle.3.group",
            title: "settings.tabs.title",
            subtitle: Self.tabVisibilitySubtitle,
            reason: .openParentalSettings,
            requiresPIN: { dependencies.parentalGateRequiredForSessionAction() },
            tileTint: .indigo
        ) {
            TabVisibilitySettingsView()
        }
    }

    @ViewBuilder
    private var aboutTiles: some View {
        SettingsTile(
            icon: "chart.bar.xaxis",
            title: "settings.stats.title",
            subtitle: "settings.stats.subtitle",
            tileTint: .teal
        ) {
            WatchStatsView()
        }

        SettingsTile(
            icon: "sparkles",
            title: "settings.changelog.title",
            subtitle: "settings.changelog.subtitle"
        ) {
            ChangelogListView()
        }

        SettingsTile(
            icon: "doc.text",
            title: "settings.licenses.title",
            subtitle: "settings.licenses.subtitle",
            tileTint: .gray
        ) {
            LicensesView()
        }
    }

    @ViewBuilder
    private var troubleshootingTiles: some View {
        SettingsTile(
            icon: "text.alignleft",
            title: "settings.log.title",
            subtitle: "settings.log.subtitle",
            tileTint: .gray
        ) {
            DiagnosticLogView()
        }

        SettingsTile(
            icon: "internaldrive",
            title: "settings.cachedData.title",
            subtitle: "settings.cachedData.subtitle",
            tileTint: .gray
        ) {
            CachedDataView()
        }
    }

    private var seerrSubtitle: LocalizedStringKey {
        appState.isSeerrConnected ? "settings.seerr.subtitle.connected" : "settings.seerr.subtitle.notConnected"
    }

    // MARK: - Server Info

    private var serverInfo: some View {
        // Each column takes an equal share of the width, so the middle item's centre sits on the
        // screen centre regardless of the columns' differing text widths.
        HStack(alignment: .top, spacing: 16) {
            infoItem(label: "settings.about.version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")

            if let server = appState.activeServer, let version = server.version {
                infoItem(label: "settings.about.serverVersion", value: version)
            }

            if let server = appState.activeServer {
                infoItem(label: "settings.about.serverAddress", value: server.url.host ?? "")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
    }

    private func infoItem(label: LocalizedStringKey, value: String) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.subheadline)
                .fontWeight(.medium)
                .multilineTextAlignment(.center)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - About

    /// Brand footer with app version + credit, below the logout button.
    private var aboutFooter: some View {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return VStack(spacing: 12) {
            footerLogo
                .aspectRatio(contentMode: .fit)
                .frame(width: 96, height: 96)
            Text(verbatim: "\(AppBrand.displayName) \(version) (\(build))")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
            // The engine is a separate product with its own release line, and a playback report is
            // read against its version rather than the app's (AetherPlayer#7).
            // verbatim: a version number is not translatable, and without it the string catalog
            // grows an empty "AetherEngine %@" key on every build that extracts strings.
            Text(verbatim: "AetherEngine \(AetherEngine.version)")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
            // TMDB attribution, required by their API terms wherever their data/imagery is displayed.
            Text("settings.about.tmdbAttribution")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 600)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 32)
    }

    private var footerLogo: some View {
        Image(.mediaflowLogo)
            .resizable()
            .renderingMode(.template)
            .foregroundStyle(.primary)
            .opacity(0.85)
    }

    // MARK: - Logout

    private var logoutButton: some View {
        // No destructive role: tvOS renders hard-to-read dark red; SettingsTileButtonStyle sidesteps the tint trap.
        Button {
            showLogoutConfirm = true
        } label: {
            Label("settings.logout", systemImage: "rectangle.portrait.and.arrow.right")
                .font(.body)
                .fontWeight(.medium)
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
        }
        .buttonStyle(SettingsTileButtonStyle())
        .disabled(isResetting)
        #if !os(tvOS)
        .padding(.top, 12)
        #endif
    }

    private func performLogout() {
        guard dependencies.parentalGateRequiredForSessionAction() else {
            finishLogout()
            return
        }
        Task {
            await Self.letTheAlertGo()
            if await dependencies.parentalGate.challenge(reason: .logout) {
                finishLogout()
            }
        }
    }

    /// A modal cannot go up while the one before it is still animating away: UIKit refuses and the
    /// cover is dropped without a word. These actions run from an alert button, so the alert is
    /// still on its way out when the PIN prompt asks for the screen. Same wait the deep-link
    /// handover in AppRouter takes.
    private static func letTheAlertGo() async {
        try? await Task.sleep(for: .milliseconds(300))
    }

    private func finishLogout() {
        // Log Out drops every server and profile on the device, so every download goes with them;
        // awaited first, while the session can still tell the server to stop a running transcode.
        Task {
            await dependencies.purgeDownloads(.everything)
            try? dependencies.clearSession()
            dependencies.clearSessionResidue()
            appState.logout()
        }
    }

    // MARK: - Reset

    /// Log Out stops at credentials and servers on purpose. This is the one that also takes the
    /// preferences, for a device that should look like a first launch again (Sodalite#76).
    private var resetButton: some View {
        Button {
            showResetConfirm = true
        } label: {
            Label("settings.reset.button", systemImage: "arrow.counterclockwise")
                .font(.body)
                .fontWeight(.medium)
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
        }
        .buttonStyle(SettingsTileButtonStyle())
        .disabled(isResetting)
    }

    /// Confirmation first, PIN second, for both session actions: a tap answers immediately, and the
    /// prompt names what is about to go before anything asks the user to prove they may do it.
    private func performReset(deleteCloudCopy: Bool) {
        isResetting = true
        Task {
            // A reset takes the Guardian PIN with it, so a device that has one proves it here.
            // Stricter than the session actions, which only ask while a protected profile is
            // active: by then the lock itself is what is being removed.
            if dependencies.isGuardianPINSet() {
                await Self.letTheAlertGo()
                guard await dependencies.parentalGate.challenge(reason: .logout) else {
                    isResetting = false
                    return
                }
            }
            await dependencies.resetToFactoryState(deleteCloudCopy: deleteCloudCopy)
            appState.logout()
            isResetting = false
        }
    }
}

#if os(iOS) || os(tvOS)
@MainActor
@Observable
final class QuickConnectAuthorization {
    var code = ""
    private(set) var isSubmitting = false
    private(set) var authorized = false
    private(set) var failure: LocalizedStringKey?

    var canSubmit: Bool { code.count == 6 && !isSubmitting && !authorized }

    func normalizeCode() {
        code = String(code.filter { $0.isASCII && $0.isNumber }.prefix(6))
        failure = nil
    }

    func authorize(in dependencies: DependencyContainer) async {
        guard canSubmit else { return }
        let submittedCode = code
        guard let profile = dependencies.activeProfileRef() else {
            failure = "settings.mobile.quickConnect.failed"
            return
        }
        isSubmitting = true
        failure = nil
        defer { isSubmitting = false }
        do {
            authorized = try await dependencies.jellyfinAuthService.authorizeQuickConnect(code: submittedCode) {
                dependencies.isActiveProfile(profile)
            }
            if !authorized { failure = "settings.mobile.quickConnect.invalid" }
        } catch APIError.unauthorized {
            failure = "settings.mobile.quickConnect.unavailable"
        } catch APIError.httpError(statusCode: 404, data: _) {
            failure = "settings.mobile.quickConnect.invalid"
        } catch is CancellationError {
            return
        } catch {
            failure = "settings.mobile.quickConnect.failed"
        }
    }
}

struct RequestAdministrationSettingsView: View {
    private struct Session: Equatable {
        let profile: ProfileKey?
        let user: SeerrUser?
    }

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @State private var loaded: (session: Session, model: CatalogViewModel)?

    private var session: Session { Session(profile: appState.profileKey, user: appState.activeSeerrUser) }

    var body: some View {
        Group {
            if let loaded, loaded.session == session, session.user?.canManageRequests == true {
                CatalogAllRequestsView(viewModel: loaded.model)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("settings.mobile.administration")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: session) { [session] in
            guard session.user?.canManageRequests == true else { loaded = nil; return }
            let viewModel = CatalogViewModel(discoverService: dependencies.seerrDiscoverService,
                                            requestService: dependencies.seerrRequestService,
                                            mediaService: dependencies.seerrMediaService)
            loaded = (session, viewModel)
            await viewModel.loadAllRequests()
            await viewModel.refreshAllRequestsCounts()
        }
    }
}
#endif

#if os(tvOS)
private struct TVQuickConnectAuthorizationView: View {
    @Environment(\.dependencies) private var dependencies
    @State private var authorization = QuickConnectAuthorization()

    var body: some View {
        @Bindable var authorization = authorization
        VStack(alignment: .leading, spacing: 26) {
            Text("auth.quickConnect.title")
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
            Text("settings.mobile.quickConnect.instructions")
                .foregroundStyle(.secondary)

            TextField("settings.mobile.quickConnect.code", text: $authorization.code)
                .monospacedDigit()
                .keyboardType(.numberPad)
                .accessibilityIdentifier("tv.quickConnect.code")
                .disabled(authorization.isSubmitting || authorization.authorized)
                .onChange(of: authorization.code) { authorization.normalizeCode() }

            if authorization.authorized {
                Label("settings.mobile.quickConnect.success", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if let failure = authorization.failure {
                Text(failure).foregroundStyle(.red)
            }

            Button {
                Task { await authorization.authorize(in: dependencies) }
            } label: {
                if authorization.isSubmitting {
                    ProgressView()
                } else {
                    Text("settings.mobile.quickConnect.authorize")
                }
            }
            .buttonStyle(.glass)
            .foregroundStyle(.primary)
            .disabled(!authorization.canSubmit && !authorization.isSubmitting)
        }
        .frame(maxWidth: 850)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .screenContentInset()
    }
}

private extension EnvironmentValues {
    @Entry var usesGroupedTVSettingsTiles = false
}
#endif

// MARK: - Section Header

/// Group title over a run of settings rows or tiles. `topPadding` is 0 where the container's own
/// spacing already separates the groups, or above the first group on a screen.
struct SettingsSectionHeader: View {
    private let text: Text
    private let topPadding: CGFloat

    init(_ key: LocalizedStringKey, topPadding: CGFloat = 24) {
        text = Text(key)
        self.topPadding = topPadding
    }

    /// For a name that is not translated.
    init(verbatim: String, topPadding: CGFloat = 24) {
        text = Text(verbatim: verbatim)
        self.topPadding = topPadding
    }

    var body: some View {
        text
            .font(.title3)
            .fontWeight(.semibold)
            .foregroundStyle(.secondary)
            .padding(.top, topPadding)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Settings Tile

struct SettingsTile<Destination: View>: View {
    let icon: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    var tileTint: Color = .blue
    @ViewBuilder let destination: () -> Destination

    var body: some View {
        NavigationLink {
            destination()
                .hidesShellTabBar()
                .themedNavigationDestination()
                #if os(tvOS)
                .environment(\.usesGroupedTVSettingsTiles, false)
                #endif
        } label: {
            SettingsTileLabel(icon: icon, title: title, subtitle: subtitle, tileTint: tileTint)
        }
        .buttonStyle(SettingsTileButtonStyle())
    }
}

/// SettingsTile that presents the Guardian-PIN challenge when `requiresPIN()`, navigating only on success.
struct GatedSettingsTile<Destination: View>: View {
    let icon: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let reason: PINReason
    let requiresPIN: () -> Bool
    var tileTint: Color = .blue
    @ViewBuilder let destination: () -> Destination

    @Environment(\.dependencies) private var dependencies
    @State private var navigate = false

    var body: some View {
        Button { gateThenNavigate() } label: {
            SettingsTileLabel(icon: icon, title: title, subtitle: subtitle, tileTint: tileTint)
        }
        .buttonStyle(SettingsTileButtonStyle())
        .navigationDestination(isPresented: $navigate) {
            destination()
                .hidesShellTabBar()
                .themedNavigationDestination()
                #if os(tvOS)
                .environment(\.usesGroupedTVSettingsTiles, false)
                #endif
        }
    }

    private func gateThenNavigate() {
        guard requiresPIN() else { navigate = true; return }
        let profile = dependencies.activeProfileRef()
        Task {
            if await dependencies.parentalGate.challenge(reason: reason), dependencies.isActiveProfile(profile) {
                navigate = true
            }
        }
    }
}

private struct SettingsTileLabel: View {
    let icon: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    let tileTint: Color

    #if os(tvOS)
    @Environment(\.usesGroupedTVSettingsTiles) private var isGrouped
    #else
    private let isGrouped = false
    #endif

    var body: some View {
        HStack(spacing: isGrouped ? 20 : 28) {
            symbol
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.medium))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, isGrouped ? 16 : 20)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) {
            if isGrouped {
                Rectangle().fill(Color.primary.opacity(0.08))
                    .frame(height: 1)
                    .padding(.leading, 94)
                    .padding(.trailing, 22)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private var symbol: some View {
        if isGrouped {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 52, height: 52)
                .background(tileTint.gradient, in: .rect(cornerRadius: 13))
                .accessibilityHidden(true)
        } else {
            Image(systemName: icon)
                .font(.title2)
                .frame(width: 56)
                .foregroundStyle(.tint)
        }
    }
}

struct SettingsTileButtonStyle: ButtonStyle {
    /// The screen's primary action wears the accent fill instead of the resting white 0.05 tile.
    /// On an OLED-black backdrop that tile is nearly invisible, so a setup step that ends in one
    /// reads as already finished and the user navigates away mid-flow (Sodalite#82). Fill values
    /// match GlassButtonStyle's prominent variant so a primary action looks the same everywhere.
    var isProminent: Bool = false
    #if os(tvOS)
    @Environment(\.isFocused) private var isFocused
    @Environment(\.usesGroupedTVSettingsTiles) private var isGrouped
    #endif
    #if os(iOS)
    @Environment(\.usesMobileSettingsAppearance) private var usesMobileSettingsAppearance
    @Environment(\.colorScheme) private var colorScheme
    #endif
    /// A custom ButtonStyle must self-dim when disabled; the default bordered style auto-dims, this one doesn't.
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearanceTheme) private var appearanceTheme

    func makeBody(configuration: Configuration) -> some View {
        #if os(tvOS)
        let active = isFocused
        #else
        let active = configuration.isPressed
        #endif
        return configuration.label
            // Same fill as GlassButtonStyle's prominent variant, so the same rule about what goes
            // on top of it applies (Sodalite#111). Only the prominent tile: a resting tile is a dim
            // white on a dark ground, and its label is the call site's to colour.
            .foregroundStyle(labelStyle)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(fill(active: active))
            )
            .focusStroke(cornerRadius: 16, isFocused: active)
            .focusResponse(.tile, isFocused: active)
            .opacity(isEnabled ? 1.0 : 0.4)
    }

    private func fill(active: Bool) -> AnyShapeStyle {
        #if os(tvOS)
        if isGrouped { return AnyShapeStyle(Color.primary.opacity(active ? 0.13 : 0)) }
        #endif
        #if os(iOS)
        if usesMobileSettingsAppearance {
            let opacity = isProminent ? (active ? 0.9 : 0.7) : (active ? 0.15 : 0.05)
            return AnyShapeStyle(Color.primary.opacity(opacity))
        }
        #endif
        if isProminent {
            return AnyShapeStyle(TintShapeStyle.tint.opacity(active ? 0.9 : 0.7))
        }
        return AnyShapeStyle(Color.white.opacity(active ? 0.15 : 0.05))
    }

    private var labelStyle: AnyShapeStyle {
        guard isProminent else { return AnyShapeStyle(.foreground) }
        #if os(iOS)
        if usesMobileSettingsAppearance {
            return AnyShapeStyle(colorScheme == .dark ? Color.black : Color.white)
        }
        #endif
        return AnyShapeStyle(appearanceTheme.palette.foreground.color)
    }
}

/// Pass-through style for cards drawing their own focus ring; suppresses tvOS' thick white halo (any custom ButtonStyle suffices).
struct BareButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// Focus stroke+scale+shadow without bg fill, for buttons that paint their own backdrop; .plain would tint the label + draw the white halo.
struct GhostTileButtonStyle: ButtonStyle {
    #if os(tvOS)
    @Environment(\.isFocused) private var isFocused
    #endif
    @Environment(\.isEnabled) private var isEnabled
    /// Matches the rounded shape of the button's own label background.
    var cornerRadius: CGFloat = 16

    func makeBody(configuration: Configuration) -> some View {
        #if os(tvOS)
        let active = isFocused
        #else
        let active = configuration.isPressed
        #endif
        return configuration.label
            .focusStroke(cornerRadius: cornerRadius, isFocused: active)
            .focusResponse(.tile, isFocused: active)
            .opacity(isEnabled ? 1.0 : 0.4)
    }
}
