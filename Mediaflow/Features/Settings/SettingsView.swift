import AetherEngine
import SwiftUI

#if os(iOS) || os(tvOS)
enum MobileSettingsPage: String, Hashable {
    case account, profiles, appearance, shelves, assistant, library, tabs, parental
    case playback, subtitles, playerControls, downloads, storage
    case servers, seerr, cloud, kinopoisk
    case statistics, changelog, licenses, diagnostics
    #if os(iOS)
    case spotlight, administration
    #endif

    var title: LocalizedStringResource {
        switch self {
        case .account: "settings.mobile.profile.mine"
        case .profiles: "settings.mobile.profile.manage"
        case .appearance: "settings.appearance.title"
        case .shelves: "settings.mobile.home.title"
        case .assistant: "settings.assistant.title"
        case .library: "settings.mobile.library.customize"
        case .tabs: "settings.tabs.title"
        case .parental: "settings.parental.title"
        case .playback: "settings.playback.title"
        case .subtitles: "player.subtitles"
        case .playerControls: "settings.playerControls.title"
        case .downloads: "settings.downloads.title"
        #if os(iOS)
        case .spotlight: "settings.spotlight.title"
        case .administration: "settings.mobile.administration"
        #endif
        case .storage: "settings.mobile.storage"
        case .servers: "multiServer.settings.entry.title"
        case .seerr: "settings.seerr.title"
        case .kinopoisk: "settings.kinopoisk.title"
        case .cloud: "settings.cloudSync.title"
        case .statistics: "settings.stats.title"
        case .changelog: "settings.changelog.title"
        case .licenses: "settings.licenses.title"
        case .diagnostics: "settings.log.title"
        }
    }

    var icon: (symbol: String, tint: Color) {
        switch self {
        case .account: ("person.crop.circle", .blue)
        case .profiles: ("person.2.fill", .blue)
        case .appearance: ("sun.max.fill", .orange)
        case .shelves: ("square.grid.2x2.fill", .blue)
        case .assistant: ("sparkles", .purple)
        case .library: ("rectangle.stack.fill", .blue)
        case .tabs: ("rectangle.3.group.fill", .indigo)
        case .parental: ("lock.shield.fill", .red)
        case .playback: ("play.circle.fill", .purple)
        case .subtitles: ("captions.bubble.fill", .cyan)
        case .playerControls: ("slider.horizontal.3", .purple)
        case .downloads: ("arrow.down.circle.fill", .indigo)
        #if os(iOS)
        case .spotlight: ("magnifyingglass", .blue)
        case .administration: ("shield.lefthalf.filled", .red)
        #endif
        case .storage: ("internaldrive.fill", .gray)
        case .servers: ("server.rack", .teal)
        case .seerr: ("tray.and.arrow.down.fill", .orange)
        case .kinopoisk: ("film", .orange)
        case .cloud: ("icloud.fill", .blue)
        case .statistics: ("chart.bar.xaxis", .teal)
        case .changelog: ("sparkles", .blue)
        case .licenses: ("doc.text.fill", .gray)
        case .diagnostics: ("stethoscope", .gray)
        }
    }

    func pinReason(dependencies: DependencyContainer) -> PINReason? {
        if self == .parental { return dependencies.isGuardianPINSet() ? .openParentalSettings : nil }
        guard dependencies.parentalGateRequiredForSessionAction() else { return nil }
        switch self {
        case .profiles, .tabs, .seerr: return .openParentalSettings
        #if os(iOS)
        case .administration: return .openParentalSettings
        #endif
        case .servers, .cloud: return .serverManagement
        default: return nil
        }
    }

    static func sections(canAdministerServer: Bool) -> [(title: LocalizedStringKey, pages: [Self])] {
        var personalization: [Self] = [.appearance, .library, .shelves, .assistant, .tabs]
        #if os(iOS)
        personalization.append(.spotlight)
        if canAdministerServer { personalization.append(.administration) }
        #endif
        personalization.append(.parental)
        return [
            ("settings.mobile.personalization", personalization),
            ("tab.settings", [.playback, .subtitles, .playerControls, .downloads, .storage]),
            ("settings.mobile.services", [.servers, .seerr, .kinopoisk, .cloud]),
            ("settings.mobile.about", [.statistics, .changelog, .licenses, .diagnostics])
        ]
    }

    static func matches(_ query: String, accountName: String, canAdministerServer: Bool) -> [Self] {
        let pages = [.account, .profiles] + sections(canAdministerServer: canAdministerServer).flatMap(\.pages)
        return pages.filter { page in
            String(localized: page.title).localizedStandardContains(query)
                || (page == .account && accountName.localizedStandardContains(query))
        }
    }

    @ViewBuilder
    func destination<Account: View>(@ViewBuilder account: () -> Account) -> some View {
        switch self {
        case .account: account()
        case .profiles: ProfileSettingsView()
        case .appearance: AppearanceSettingsView()
        case .shelves: HomeCustomizeView()
        case .library: HomeCustomizeView(librariesOnly: true)
        case .tabs: TabVisibilitySettingsView()
        case .parental: ParentalControlsSettingsView()
        case .playback: PlaybackSettingsView()
        case .subtitles: PlaybackSettingsView(subtitlesOnly: true)
        case .playerControls: PlayerControlsSettingsView()
        case .storage: CachedDataView()
        case .servers: ServerManagementView()
        case .seerr: SeerrSettingsView()
        case .kinopoisk: KinopoiskImportView()
        case .cloud: CloudSyncSettingsView()
        case .statistics: StatisticsView()
        case .changelog: ChangelogListView()
        case .licenses: LicensesView()
        case .diagnostics: DiagnosticLogView()
        #if os(iOS)
        case .assistant: AssistantModelSettingsView()
        case .downloads: DownloadSettingsView()
        case .spotlight: SpotlightSettingsView()
        case .administration: ServerAdministrationView()
        #else
        case .assistant: AssistantModelSettingsView()
        case .downloads:
            TVSettingsAvailabilityPage(
                page: self,
                message: String(localized: "settings.tv.downloads.availability", defaultValue:
                    "Offline downloads are available on iPhone and iPad.")
            )
        #endif
        }
    }

    @ViewBuilder var directoryIcon: some View {
        if self == .kinopoisk { KinopoiskSettingsIcon() }
        else { SettingsDirectoryIcon(symbol: icon.symbol, tint: icon.tint) }
    }
}

struct SettingsDirectoryIcon: View {
    let symbol: String
    let tint: Color

    var body: some View {
        #if os(tvOS)
        let size: CGFloat = 44
        #else
        let size: CGFloat = 32
        #endif
        Image(systemName: symbol)
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(tint.gradient, in: .rect(cornerRadius: size / 4))
            .accessibilityHidden(true)
    }
}
#endif

struct SettingsView: View {
    /// Settings uses this to leave the avatar's presentation at its root.
    var onClose: (() -> Void)? = nil
    #if os(iOS) || os(tvOS)
    var initialMobilePage: MobileSettingsPage? = nil
    #endif

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies

    #if !os(tvOS)
    @Environment(\.scenePhase) private var scenePhase
    @State private var administrator: JellyfinAdministration?
    private var canAdministerServer: Bool { administrator?.active == true }
    #endif

    @State private var showLogoutConfirm = false
    @State private var showResetConfirm = false
    /// Latches the buttons while the reset runs; deleting the iCloud copy is a round trip.
    @State private var isResetting = false
    /// False while a sub-settings page is pushed over the root, so the gear sheet's swipe-down
    /// cannot throw away the whole stack from three levels deep.
    @State private var isAtRoot = true
    #if os(tvOS)
    @State private var tvPage: MobileSettingsPage?
    @Environment(\.shellPageFocusRequest) private var pageFocusRequest
    @Environment(\.focusShellTab) private var focusShellTab
    @FocusState private var directoryFocus: MobileSettingsPage?
    @Namespace private var settingsOwner
    #endif

    var body: some View {
        ThemeNavigationStack {
            #if os(iOS)
            MobileSettingsRoot(onClose: onClose, onLogout: { showLogoutConfirm = true },
                               onReset: { showResetConfirm = true }, isResetting: isResetting,
                               isAtRoot: $isAtRoot, initialPage: initialMobilePage)
                .onAppear { InterfaceDiagnostics.shared.mark(.settingsAppeared) }
                .onDisappear { InterfaceDiagnostics.shared.mark(.settingsDisappeared) }
            #elseif os(tvOS)
            Group {
                if let initialMobilePage {
                    initialMobilePage.destination { tvAccount }
                } else {
                    tvSettingsRoot
                }
            }
            .onExitCommandIfEnabled(onClose != nil && tvPage == nil) { onClose?() }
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
        #elseif os(tvOS)
        .environment(\.closeTVSettings, onClose.map { ViewAction(owner: settingsOwner, perform: $0) })
        .environment(\.usesFlatControlFocus, true)
        #endif
        #if !os(tvOS)
        .environment(\.serverAdministration, canAdministerServer ? administrator : nil)
        .task(id: scenePhase != .background ? StatisticsIdentity(appState: appState, dependencies: dependencies) : nil) {
            guard scenePhase != .background, let identity = StatisticsIdentity(appState: appState, dependencies: dependencies)
            else { administrator?.revoke(); administrator = nil; return }
            administrator?.revoke()
            administrator = nil
            while !Task.isCancelled, identity.isCurrent(appState: appState, dependencies: dependencies) {
                guard let service = administrator ?? JellyfinAdministration(
                    identity: identity, appState: appState, dependencies: dependencies
                ) else { break }
                do {
                    try await service.verify()
                    guard !Task.isCancelled, service.active else { break }
                    administrator = service
                } catch {
                    guard !Task.isCancelled else { break }
                    service.revoke()
                    administrator = nil
                }
                try? await Task.sleep(for: .seconds(20))
            }
        }
        .onDisappear { administrator?.revoke(); administrator = nil }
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
            VStack(alignment: .leading, spacing: 32) {
                TVSettingsHeader(title: Text("tab.settings")) {
                    EmptyView()
                } trailing: {
                    if let onClose {
                        TVSettingsGlassButton(symbol: "xmark", title: "common.close", action: onClose)
                            .accessibilityIdentifier("tv.settings.close")
                    }
                }
                tvDirectorySection(pages: [.account, .profiles])
                let sections = MobileSettingsPage.sections(canAdministerServer: false)
                ForEach(sections.indices, id: \.self) { index in
                    tvDirectorySection(sections[index].title, pages: sections[index].pages)
                }
                Text("settings.about.tmdbAttribution")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: 1120)
            .frame(maxWidth: .infinity)
            .screenContentInset()
        }
        .hidesNavigationBarChrome()
        .drivesShellBar()
        .onChange(of: pageFocusRequest) {
            guard onClose == nil, tvPage == nil else { return }
            directoryFocus = .account
        }
        .navigationDestination(item: $tvPage) { page in
            page.destination { tvAccount }
                .hidesShellTabBar()
                .themedNavigationDestination()
        }
    }

    private func tvDirectorySection(_ title: LocalizedStringKey? = nil, pages: [MobileSettingsPage]) -> some View {
        TVSettingsGroup(title, separatorLeading: 86) {
            ForEach(pages, id: \.self, content: tvDirectoryRow)
            if pages.last == .diagnostics,
               let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
                HStack(spacing: 20) {
                    SettingsDirectoryIcon(symbol: "info.circle.fill", tint: .gray)
                    Text("settings.about.version")
                    Spacer(minLength: 12)
                    Text(verbatim: version).monospacedDigit().foregroundStyle(.secondary)
                }
                .padding(.horizontal, 22)
                .frame(minHeight: 76)
            }
        }
    }

    private func tvDirectoryRow(_ page: MobileSettingsPage) -> some View {
        Button {
            tvAfterPIN(page.pinReason(dependencies: dependencies)) { tvPage = page }
        } label: {
            HStack(spacing: 20) {
                if page == .account {
                    avatar.frame(width: 62, height: 62)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: appState.activeUser?.name ?? AppBrand.displayName).font(.headline)
                        Text("settings.mobile.profile.summary").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    page.directoryIcon
                    Text(page.title)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, page == .account ? 16 : 10)
            .frame(minHeight: 76)
            .contentShape(Rectangle())
        }
        .buttonStyle(SettingsTileButtonStyle())
        .focused($directoryFocus, equals: page)
        .onFocusMoveUp(page == .account && onClose == nil ? focusShellTab : nil)
        .accessibilityIdentifier("tv.settings.page.\(page.rawValue)")
    }

    private var tvAccount: some View {
        TVSettingsPage(title: Text("settings.mobile.profile.mine"), onClose: initialMobilePage != nil ? onClose : nil) {
            TVSettingsGroup {
                HStack(spacing: 22) {
                    avatar.frame(width: 70, height: 70)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: appState.activeUser?.name ?? AppBrand.displayName).font(.headline)
                        if let server = appState.activeServer {
                            Text(verbatim: server.name).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(22)
                if let server = appState.activeServer {
                    if let version = server.version {
                        LabeledContent("settings.about.serverVersion", value: version).padding(22)
                    }
                    if let host = server.url.host {
                        LabeledContent("settings.about.serverAddress", value: host).padding(22)
                    }
                    FirstRunReplayButton()
                }
            }
            TVSettingsGroup {
                tvAccountAction("settings.logout", action: { showLogoutConfirm = true })
                tvAccountAction("settings.reset.button", action: { showResetConfirm = true })
            }
        }
    }

    private func tvAccountAction(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
        }
        .buttonStyle(SettingsTileButtonStyle())
        .disabled(isResetting)
    }

    private func tvAfterPIN(_ reason: PINReason?, perform: @escaping () -> Void) {
        guard let reason else { perform(); return }
        let profile = dependencies.activeProfileRef()
        Task {
            if await dependencies.parentalGate.challenge(reason: reason), dependencies.isActiveProfile(profile) {
                perform()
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

    #if os(macOS)
    private var settingsList: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingsSectionHeader("settings.section.account", topPadding: 0)
            profileTile
            if canAdministerServer {
                GatedSettingsTile(icon: "shield.lefthalf.filled", title: "settings.mobile.administration",
                                  subtitle: "multiServer.settings.entry.title", reason: .openParentalSettings,
                                  requiresPIN: { dependencies.parentalGateRequiredForSessionAction() }, tileTint: .red) {
                    ServerAdministrationView()
                }
            }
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
    }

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

        SettingsTile(icon: "film", title: "settings.kinopoisk.title", subtitle: "settings.kinopoisk.subtitle",
                     usesKinopoiskIcon: true) {
            KinopoiskImportView()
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

    }

    @ViewBuilder
    private var interfaceTiles: some View {
        #if os(macOS)
        SettingsTile(
            icon: "magnifyingglass",
            title: "settings.spotlight.title",
            subtitle: "settings.spotlight.toggle",
            tileTint: .blue
        ) {
            SpotlightSettingsView()
        }
        #endif
        SettingsTile(
            icon: "paintpalette",
            title: "settings.appearance.title",
            subtitle: "settings.appearance.subtitle.short",
            tileTint: .orange
        ) {
            AppearanceSettingsView()
        }

        SettingsTile(
            icon: "rectangle.stack",
            title: "settings.mobile.library.customize",
            subtitle: "home.customize.libraries.description"
        ) {
            HomeCustomizeView(librariesOnly: true)
        }

        SettingsTile(
            icon: "square.grid.2x2",
            title: "settings.mobile.home.title",
            subtitle: "settings.home.customizeSubtitle"
        ) {
            HomeCustomizeView()
        }

        // Gated: hiding the Catalog tab is a parental measure (upstream #62), so an unlocked
        // profile must not be able to switch it back on.
        GatedSettingsTile(
            icon: "rectangle.3.group",
            title: "settings.tabs.title",
            subtitle: "settings.tabs.subtitle.order",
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
            StatisticsView()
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
        diagnosticLogTile
        cachedDataTile
    }

    private var diagnosticLogTile: some View {
        SettingsTile(
            icon: "text.alignleft",
            title: "settings.log.title",
            subtitle: "settings.log.subtitle",
            tileTint: .gray
        ) {
            DiagnosticLogView()
        }
    }

    private var cachedDataTile: some View {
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
    #endif

    // MARK: - Server Info

    private var serverInfo: some View {
        VStack(spacing: 20) {
            // Equal-width columns centre the middle item regardless of the length of the values.
            HStack(alignment: .top, spacing: 16) {
                infoItem(label: "settings.about.version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")

                if let server = appState.activeServer, let version = server.version {
                    infoItem(label: "settings.about.serverVersion", value: version)
                }

                if let server = appState.activeServer {
                    infoItem(label: "settings.about.serverAddress", value: server.url.host ?? "")
                }
            }
            FirstRunReplayButton()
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
            await dependencies.clearSessionResidue()
            appState.logout()
        }
    }

    // MARK: - Reset

    /// Log Out stops at credentials and servers on purpose. This is the one that also takes the
    /// preferences, for a device that should look like a first launch again (upstream #76).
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

#endif

#if os(tvOS)
struct TVSettingsGlassButton: View {
    let symbol: String
    let title: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.headline.weight(.semibold))
                .tvIconButtonFace(diameter: 58)
        }
        .tvIconButtonStyle()
        .accessibilityLabel(Text(title))
    }
}

/// Standalone commands use the same height and focus tint as grouped settings rows.
struct TVSettingsActionStyle: ButtonStyle {
    @Environment(\.isFocused) private var focused
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 22)
            .frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
            .background(.white.opacity(0.16), in: .rect(cornerRadius: 16))
            .tvSettingsRowFocus(.row, isFocused: focused)
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.4)
    }
}

/// Keeps the row neutral and uses color on the switch itself for its current value.
struct TVSettingsSwitchStyle: ToggleStyle {
    var showsLabel = true
    /// A reorderable row highlights both its actions as a single surface.
    var rowHandlesFocus = false

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        let control = Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 20) {
                if showsLabel {
                    configuration.label
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Capsule()
                    .fill(configuration.isOn ? Color.green : Color.secondary.opacity(0.35))
                    .frame(width: 62, height: 36)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle().fill(.white).padding(4).frame(width: 36, height: 36)
                    }
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, showsLabel ? 22 : 8)
            .padding(.vertical, showsLabel ? 14 : 8)
            .contentShape(Rectangle())
        }
        .accessibilityRemoveTraits(.isButton)
        .accessibilityAddTraits(.isToggle)
        .accessibilityValue(Text(configuration.isOn ? "common.on" : "common.off"))

        if rowHandlesFocus {
            control.buttonStyle(BareButtonStyle())
        } else {
            control.buttonStyle(SettingsTileButtonStyle())
        }
    }
}

private struct TVSettingsHeader<Leading: View, Trailing: View>: View {
    let title: Text
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        ZStack {
            title.font(.title2.bold())
                .multilineTextAlignment(.center)
                .padding(.horizontal, 110)
                .accessibilityAddTraits(.isHeader)
            HStack {
                leading()
                Spacer(minLength: 0)
                trailing()
            }
        }
        .frame(minHeight: 76)
        .focusSectionCompat()
    }
}

struct TVSettingsPage<Content: View>: View {
    let title: Text
    private let onClose: (() -> Void)?
    private let content: Content

    @Environment(\.dismiss) private var dismiss
    @Environment(\.closeTVSettings) private var closeSettings

    init(title: Text, onClose: (() -> Void)? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.onClose = onClose
        self.content = content()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                TVSettingsHeader(title: title) {
                    if onClose == nil {
                        TVSettingsGlassButton(symbol: "chevron.backward", title: "common.back") { dismiss() }
                            .accessibilityIdentifier("tv.settings.back")
                    }
                } trailing: {
                    if let close = onClose ?? closeSettings?.perform {
                        TVSettingsGlassButton(symbol: "xmark", title: "common.close", action: close)
                            .accessibilityIdentifier("tv.settings.close")
                    }
                }
                content
            }
            .frame(maxWidth: 1120)
            .frame(maxWidth: .infinity)
            .screenContentInset()
        }
        .hidesNavigationBarChrome()
    }
}

struct TVSettingsGroup<Rows: View>: View {
    private let title: LocalizedStringKey?
    private let separatorLeading: CGFloat
    private let rows: Rows
    private let shape = RoundedRectangle(cornerRadius: 24)
    @Environment(\.colorScheme) private var colorScheme

    init(_ title: LocalizedStringKey? = nil, separatorLeading: CGFloat = 22, @ViewBuilder rows: () -> Rows) {
        self.title = title
        self.separatorLeading = separatorLeading
        self.rows = rows()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title).font(.headline).foregroundStyle(.secondary)
                    .padding(.leading, 22)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) {
                Group(subviews: rows) { subviews in
                    ForEach(subviews) { row in
                        if row.id != subviews.first?.id {
                            Divider()
                                .padding(.leading, separatorLeading)
                                .padding(.trailing, 22)
                                .accessibilityHidden(true)
                        }
                        row
                    }
                }
            }
            .environment(\.usesGroupedTVSettingsTiles, true)
            .background(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.07), in: shape)
            .clipShape(shape)
        }
    }
}

extension View {
    func tvSettingsRowFocus(_ response: FocusResponse, isFocused: Bool) -> some View {
        background {
            RoundedRectangle(cornerRadius: 16)
                .fill(Color.white.opacity(isFocused ? 0.13 : 0))
                .animation(response.animation, value: isFocused)
        }
    }
}

private struct TVSettingsAvailabilityPage: View {
    let page: MobileSettingsPage
    let message: String

    var body: some View {
        TVSettingsPage(title: Text(page.title)) {
            TVSettingsGroup {
                HStack(spacing: 20) {
                    SettingsDirectoryIcon(symbol: page.icon.symbol, tint: page.icon.tint)
                    Text(verbatim: message)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(22)
            }
        }
    }
}

struct TVQuickConnectAuthorizationView: View {
    var onClose: (() -> Void)? = nil
    @Environment(\.dependencies) private var dependencies
    @State private var authorization = QuickConnectAuthorization()

    var body: some View {
        @Bindable var authorization = authorization
        TVSettingsPage(title: Text("auth.quickConnect.title"), onClose: onClose) {
            TVSettingsGroup {
                VStack(alignment: .leading, spacing: 18) {
                    Text("settings.mobile.quickConnect.instructions").foregroundStyle(.secondary)
                    TextField("settings.mobile.quickConnect.code", text: $authorization.code)
                        .monospacedDigit()
                        .keyboardType(.numberPad)
                        .accessibilityIdentifier("tv.quickConnect.code")
                        .disabled(authorization.isSubmitting || authorization.authorized)
                        .onChange(of: authorization.code) { authorization.normalizeCode() }
                }
                .padding(22)
            }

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
            .buttonStyle(TVSettingsActionStyle())
            .disabled(!authorization.canSubmit && !authorization.isSubmitting)
        }
    }
}

extension EnvironmentValues {
    @Entry var usesGroupedTVSettingsTiles = false
    @Entry var closeTVSettings: ViewAction<Namespace.ID>?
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
    var usesKinopoiskIcon = false
    @ViewBuilder let destination: () -> Destination

    var body: some View {
        NavigationLink {
            destination()
                .hidesShellTabBar()
                .themedNavigationDestination()
        } label: {
            SettingsTileLabel(icon: icon, title: title, subtitle: subtitle, tileTint: tileTint, usesKinopoiskIcon: usesKinopoiskIcon)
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
    let subtitle: LocalizedStringKey?
    let tileTint: Color
    var usesKinopoiskIcon = false

    var body: some View {
        HStack(spacing: 28) {
            if usesKinopoiskIcon {
                KinopoiskSettingsIcon().frame(width: 56)
            } else {
                Image(systemName: icon)
                    .font(.title2)
                    .frame(width: 56)
                    .foregroundStyle(.tint)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.medium))
                if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 20)
        .contentShape(Rectangle())
    }
}

struct SettingsTileButtonStyle: ButtonStyle {
    /// The screen's primary action wears the accent fill instead of the resting white 0.05 tile.
    /// On an OLED-black backdrop that tile is nearly invisible, so a setup step that ends in one
    /// reads as already finished and the user navigates away mid-flow (upstream #82). Fill values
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

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        #if os(tvOS)
        if isGrouped {
            configuration.label
                .foregroundStyle(labelStyle)
                .tvSettingsRowFocus(.tile, isFocused: isFocused)
                .opacity(isEnabled ? 1.0 : 0.4)
        } else {
            tile(configuration, active: isFocused)
        }
        #else
        tile(configuration, active: configuration.isPressed)
        #endif
    }

    private func tile(_ configuration: Configuration, active: Bool) -> some View {
        configuration.label
            // Same fill as GlassButtonStyle's prominent variant, so the same rule about what goes
            // on top of it applies (upstream #111). Only the prominent tile: a resting tile is a dim
            // white on a dark ground, and its label is the call site's to colour.
            .foregroundStyle(labelStyle)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(fill(active: active))
            )
            #if !os(tvOS)
            .focusStroke(cornerRadius: 16, isFocused: active)
            .focusResponse(.tile, isFocused: active)
            #endif
            .opacity(isEnabled ? 1.0 : 0.4)
    }

    private func fill(active: Bool) -> AnyShapeStyle {
        #if os(iOS)
        if usesMobileSettingsAppearance {
            let opacity = isProminent ? (active ? 0.9 : 0.7) : (active ? 0.15 : 0.05)
            return AnyShapeStyle(Color.primary.opacity(opacity))
        }
        #endif
        if isProminent {
            return AnyShapeStyle(appearanceTheme.palette.control.color.opacity(active ? 0.9 : 0.7))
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
