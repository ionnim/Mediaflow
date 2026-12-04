import SwiftUI
import UIKit

enum MobileSettingsAppearance {
    static let background = Color.Theme.mobilePageBackground(light: .systemGroupedBackground)
    static let panel = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 0.17, alpha: 1) : .secondarySystemGroupedBackground
    })
}

extension EnvironmentValues {
    @Entry var usesMobileSettingsAppearance = false
    @Entry var usesGroupedSettingsControls = false
}

extension View {
    func mobileSettingsForm() -> some View {
        formStyle(.grouped)
            .mobileSettingsAppearance()
    }

    func mobileSettingsAppearance() -> some View {
        scrollContentBackground(.hidden)
            .background(MobileSettingsAppearance.background.ignoresSafeArea())
            .environment(\.usesGroupedSettingsControls, true)
            .environment(\.usesMobileSettingsAppearance, true)
            .tint(.primary)
    }

    func mobileSettingsRow() -> some View {
        listRowBackground(MobileSettingsAppearance.panel)
    }

    func mobileSettingsPanel() -> some View {
        background(MobileSettingsAppearance.panel, in: .rect(cornerRadius: 24))
    }

    func mobileSettingsSwitch() -> some View {
        toggleStyle(.switch).tint(.green)
    }

    func mobileSettingsTitle(_ title: LocalizedStringKey) -> some View {
        navigationTitle(title).navigationBarTitleDisplayMode(.inline)
    }
}

struct MobileSettingsForm<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: () -> Content

    var body: some View {
        Form(content: content)
            .mobileSettingsForm()
            .mobileSettingsTitle(title)
    }
}

struct MobileSettingsControl<Control: View>: View {
    let subtitle: LocalizedStringKey
    @ViewBuilder let control: Control
    @Environment(\.settingsValueScope) private var valueScope

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            control
                .frame(minHeight: 34)
            Text(subtitle)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if valueScope == .device { DeviceScopeMark() }
        }
        .padding(.vertical, 6)
        .mobileSettingsRow()
    }
}

struct MobileSettingsAction: View {
    let icon: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey
    var role: ButtonRole? = nil
    let action: () -> Void

    var body: some View {
        MobileSettingsControl(subtitle: subtitle) {
            Button(role: role, action: action) {
                Label(title, systemImage: icon)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
        }
    }
}

enum MobileSettingsPage: Hashable {
    case account, profiles, appearance, shelves, assistant, library, tabs, parental, administration
    case playback, subtitles, playerControls, downloads, storage
    case servers, seerr, cloud
    case statistics, changelog, licenses, diagnostics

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
        case .administration: "settings.mobile.administration"
        case .playback: "settings.playback.title"
        case .subtitles: "player.subtitles"
        case .playerControls: "settings.playerControls.title"
        case .downloads: "settings.downloads.title"
        case .storage: "settings.mobile.storage"
        case .servers: "multiServer.settings.entry.title"
        case .seerr: "settings.seerr.title"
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
        case .administration: ("shield.lefthalf.filled", .red)
        case .playback: ("play.circle.fill", .purple)
        case .subtitles: ("captions.bubble.fill", .cyan)
        case .playerControls: ("slider.horizontal.3", .purple)
        case .downloads: ("arrow.down.circle.fill", .indigo)
        case .storage: ("internaldrive.fill", .gray)
        case .servers: ("server.rack", .teal)
        case .seerr: ("tray.and.arrow.down.fill", .orange)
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
        case .profiles, .tabs, .seerr, .administration: return .openParentalSettings
        case .servers, .cloud: return .serverManagement
        default: return nil
        }
    }
}

struct MobileSettingsRoot: View {
    let onClose: (() -> Void)?
    let onLogout: () -> Void
    let onReset: () -> Void
    let isResetting: Bool
    @Binding var isAtRoot: Bool

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @State private var selectedPage: MobileSettingsPage?
    @State private var showsQuickConnect = false
    @State private var query = ""
    @FocusState private var isSearchFocused: Bool

    init(onClose: (() -> Void)?, onLogout: @escaping () -> Void, onReset: @escaping () -> Void,
         isResetting: Bool, isAtRoot: Binding<Bool>, initialPage: MobileSettingsPage?) {
        self.onClose = onClose
        self.onLogout = onLogout
        self.onReset = onReset
        self.isResetting = isResetting
        _isAtRoot = isAtRoot
        _selectedPage = State(initialValue: initialPage)
    }

    private var name: String { appState.activeUser?.name ?? AppBrand.displayName }
    private var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "" }
    private var canManageRequests: Bool {
        SeerrSurfacePolicy.browsingEnabled(appState: appState, appearance: dependencies.appearancePreferences)
            && appState.activeSeerrUser?.canManageRequests == true
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 27) {
                let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
                if search.isEmpty {
                    section(pages: [.account, .profiles])
                    ForEach(groups.indices, id: \.self) { index in
                        section(groups[index].title, pages: groups[index].pages)
                    }
                } else {
                    let pages = ([MobileSettingsPage.account, .profiles] + groups.flatMap(\.pages)).filter { page in
                        String(localized: page.title).localizedStandardContains(search)
                            || (page == .account && name.localizedStandardContains(search))
                    }
                    if pages.isEmpty {
                        ContentUnavailableView.search(text: search)
                    } else {
                        section(pages: pages)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 22)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background { MobileSettingsAppearance.background.ignoresSafeArea() }
        .safeAreaInset(edge: .top, spacing: 0) { heading }
        .safeAreaInset(edge: .bottom) {
            MobileBrowseSearchField(text: $query, prompt: "tab.search", focus: $isSearchFocused)
                .padding(.horizontal, 24)
                .padding(.vertical, 5)
                .frame(maxWidth: 680)
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(item: $selectedPage) { page in
            pageContent(page)
                .toolbar(.visible, for: .navigationBar)
                .toolbar {
                    if let onClose {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("common.close", systemImage: "xmark", action: onClose)
                                .labelStyle(.iconOnly)
                                .foregroundStyle(.primary)
                                .accessibilityIdentifier("settings.mobile.close")
                        }
                    }
                }
                .themedNavigationDestination()
        }
        .sheet(isPresented: $showsQuickConnect) { MobileQuickConnectSheet() }
        .onChange(of: selectedPage, initial: true) { _, page in isAtRoot = page == nil }
    }

    private var groups: [(title: LocalizedStringKey, pages: [MobileSettingsPage])] {
        [
            ("settings.mobile.personalization", [.appearance, .shelves, .assistant, .library, .tabs]
                + (canManageRequests ? [.administration] : []) + [.parental]),
            ("tab.settings", [.playback, .subtitles, .playerControls, .downloads, .storage]),
            ("settings.mobile.services", [.servers, .seerr, .cloud]),
            ("settings.mobile.about", [.statistics, .changelog, .licenses, .diagnostics])
        ]
    }

    private var heading: some View {
        HStack {
            headerButton(symbol: "qrcode", title: "auth.quickConnect.title", action: openQuickConnect)
            Spacer(minLength: 0)
            Text("tab.settings").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let onClose {
                headerButton(symbol: "xmark", title: "common.close", action: onClose)
            } else {
                Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.regularMaterial)
    }

    private func headerButton(symbol: String, title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.headline)
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
    }

    private func section(_ title: LocalizedStringKey? = nil, pages: [MobileSettingsPage]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if let title {
                Text(title).font(.headline).foregroundStyle(.secondary)
                    .padding(.leading, 17)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) {
                ForEach(pages.indices, id: \.self) { index in
                    if index > 0 { Divider().padding(.leading, 59).padding(.trailing, 16) }
                    row(pages[index])
                }
                if pages.last == .diagnostics, !version.isEmpty {
                    Divider().padding(.leading, 59).padding(.trailing, 16)
                    HStack(spacing: 12) {
                        icon("info.circle.fill", tint: .gray)
                        Text("settings.about.version")
                        Spacer()
                        Text(verbatim: version).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 56)
                }
            }
            .mobileSettingsPanel()
        }
    }

    private func row(_ page: MobileSettingsPage) -> some View {
        Button { select(page) } label: {
            HStack(spacing: 12) {
                if page == .account {
                    avatar(diameter: 54)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: name).font(.headline)
                        Text("settings.mobile.profile.summary").font(.subheadline).foregroundStyle(.secondary)
                    }
                } else {
                    icon(page.icon.symbol, tint: page.icon.tint)
                    Text(page.title)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, page == .account ? 16 : 9)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func icon(_ symbol: String, tint: Color) -> some View {
        Image(systemName: symbol).font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .frame(width: 32, height: 32)
            .background(tint.gradient, in: .rect(cornerRadius: 8))
            .accessibilityHidden(true)
    }

    private func avatar(diameter: CGFloat) -> some View {
        ProfileAvatar(name: name, url: appState.activeUser.flatMap {
            dependencies.activeProfileAvatarURL(userID: $0.id, tag: $0.primaryImageTag)
        }, diameter: diameter, font: .title2.bold(), fill: AnyShapeStyle(.gray), textStyle: AnyShapeStyle(.white))
        .accessibilityHidden(true)
    }

    private func select(_ page: MobileSettingsPage) {
        isSearchFocused = false
        performAfterPIN(page.pinReason(dependencies: dependencies)) { selectedPage = page }
    }

    private func openQuickConnect() {
        isSearchFocused = false
        let reason: PINReason? = dependencies.parentalGateRequiredForSessionAction() ? .openParentalSettings : nil
        performAfterPIN(reason) { showsQuickConnect = true }
    }

    private func performAfterPIN(_ reason: PINReason?, action: @escaping () -> Void) {
        guard let reason else { action(); return }
        let profile = dependencies.activeProfileRef()
        Task {
            guard await dependencies.parentalGate.challenge(reason: reason), dependencies.isActiveProfile(profile)
            else { return }
            action()
        }
    }

    @ViewBuilder
    private func pageContent(_ page: MobileSettingsPage) -> some View {
        switch page {
        case .account: account
        case .profiles: ProfileSettingsView()
        case .appearance: AppearanceSettingsView()
        case .shelves: HomeCustomizeView()
        case .assistant: AssistantModelSettingsView()
        case .library: HomeCustomizeView(librariesOnly: true)
        case .tabs: TabVisibilitySettingsView()
        case .parental: ParentalControlsSettingsView()
        case .administration: RequestAdministrationSettingsView()
        case .playback: PlaybackSettingsView()
        case .subtitles: PlaybackSettingsView(subtitlesOnly: true)
        case .playerControls: PlayerControlsSettingsView()
        case .downloads: DownloadSettingsView()
        case .storage: CachedDataView()
        case .servers: ServerManagementView()
        case .seerr: SeerrSettingsView()
        case .cloud: CloudSyncSettingsView()
        case .statistics: WatchStatsView()
        case .changelog: ChangelogListView()
        case .licenses: LicensesView()
        case .diagnostics: DiagnosticLogView()
        }
    }

    private var account: some View {
        MobileSettingsForm(title: "settings.mobile.profile.mine") {
            Section {
                HStack(spacing: 14) {
                    avatar(diameter: 60)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: name).font(.headline)
                        if let server = appState.activeServer {
                            Text(verbatim: server.name).foregroundStyle(.secondary)
                        }
                    }
                }
                .mobileSettingsRow()
                if let server = appState.activeServer {
                    if let version = server.version {
                        LabeledContent("settings.about.serverVersion", value: version)
                            .mobileSettingsRow()
                    }
                    if let host = server.url.host {
                        LabeledContent("settings.about.serverAddress", value: host)
                            .mobileSettingsRow()
                    }
                }
            }
            Section {
                Button("settings.logout", role: .destructive, action: onLogout)
                    .mobileSettingsRow()
                Button("settings.reset.button", role: .destructive, action: onReset).disabled(isResetting)
                    .mobileSettingsRow()
            }
        }
    }
}
