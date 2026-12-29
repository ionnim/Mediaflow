import SwiftUI

/// Shared destination for every Statistics entry. Replacing the complete subtree immediately
/// drops the previous profile's rows, filters, selection and pending requests.
struct StatisticsView: View {
    var initialSection: StatisticsSection = .live
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies

    var body: some View {
        if let identity = StatisticsIdentity(appState: appState, dependencies: dependencies),
           let server = appState.activeServer {
            StatisticsSessionView(identity: identity, serverName: server.name, initialSection: initialSection)
                .id(identity)
        } else {
            StatisticsUnavailable(title: String(localized: "settings.stats.title"),
                message: String(localized: "stats.server.signIn", defaultValue: "Sign in to a server to see statistics."))
        }
    }
}

struct StatisticsIdentity: Hashable, Identifiable {
    let profile: ProfileRef
    let credentialGeneration: UInt64
    let serverSwitch: Int
    var id: Self { self }

    init?(appState: AppState, dependencies: DependencyContainer) {
        guard appState.isAuthenticated, let server = appState.activeServer, let user = appState.activeUser else { return nil }
        self.init(profile: ProfileRef(serverID: server.id, userID: user.id), appState: appState, dependencies: dependencies)
    }

    init(profile: ProfileRef, appState: AppState, dependencies: DependencyContainer) {
        self.profile = profile
        credentialGeneration = dependencies.jellyfinCredentialGeneration
        serverSwitch = appState.serverDidSwitch
    }

    func isCurrent(appState: AppState, dependencies: DependencyContainer) -> Bool {
        self == StatisticsIdentity(appState: appState, dependencies: dependencies)
            && dependencies.isActiveProfile(profile)
    }
}

private struct StatisticsLoadKey: Hashable {
    let selection: StatisticsViewModel.Selection
    let background: Bool
    let showingMap: Bool
}

private struct StatisticsSessionView: View {
    let identity: StatisticsIdentity
    let serverName: String
    let initialSection: StatisticsSection
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var model: StatisticsViewModel?
    @State private var selectedLiveSession: StatisticsLivePlaybackTarget?
    @State private var selectedHistorySession: StatisticsHistorySelection?
    @State private var showingMap = false
    @State private var personalRefresh = 0
    @State private var initialRange = StatisticsRange(period: .all)
    @State private var legacyFilters = StatisticsObservedHistoryFilters()

    private var loadKey: StatisticsLoadKey {
        let selection = model?.selection ?? .init(section: initialSection, range: initialRange, personalRange: initialRange,
                                                  historyFilters: .init(), personalFilters: .init())
        return .init(selection: selection, background: scenePhase == .background, showingMap: showingMap)
    }

    private var concealed: Bool { scenePhase == .background || model?.requiresRevalidation == true }

    var body: some View {
        Group {
            if let model {
                switch model.role {
                case .viewer, .administrator: serverPage(model)
                case .checking, .denied:
                    status(model)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .opacity(concealed ? 0 : 1)
        .allowsHitTesting(!concealed)
        .accessibilityHidden(concealed)
        .overlay { if concealed && scenePhase != .background { ProgressView() } }
        .background { pageBackground.ignoresSafeArea() }
        .detailDestination(item: $selectedLiveSession) { target in
            if let model { StatisticsLiveSessionView(model: model, target: target, serverName: serverName) }
        }
        .detailDestination(item: $selectedHistorySession) { selection in
            if let model, sessionIsCurrent() {
                StatisticsHistoryDetails(selection: selection, model: model, serverName: serverName)
            }
        }
        .statisticsMapDestination(isPresented: $showingMap) {
            if let model {
                StatisticsLiveMapScreen(model: model, serverName: serverName)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { model?.enterBackground() }
        }
        .task(id: loadKey) {
            guard !showingMap, scenePhase != .background, sessionIsCurrent() else { return }
            let vm: StatisticsViewModel
            if let model { vm = model } else {
                let service = JellyfinStatisticsService(client: dependencies.jellyfinClient, profile: identity.profile,
                                                       isCurrent: sessionIsCurrent)
                vm = StatisticsViewModel(service: service)
                vm.section = initialSection
                vm.range = initialRange
                vm.personalRange = initialRange
                model = vm
            }
            await vm.followSelection()
        }
        .onDisappear {
            if !sessionIsCurrent() { model?.invalidate() }
        }
    }

    private func openHistory(_ selection: StatisticsHistorySelection) {
        guard sessionIsCurrent(), selection.personal || model?.role == .administrator else { return }
        selectedHistorySession = selection
    }

    private var sessionIsCurrent: @MainActor () -> Bool {
        { [appState, dependencies, identity] in
            identity.isCurrent(appState: appState, dependencies: dependencies)
        }
    }

    @ViewBuilder
    private func status(_ model: StatisticsViewModel) -> some View {
        if let failure = model.failure {
            VStack(spacing: 20) {
                StatisticsUnavailable(title: String(localized: "settings.stats.title"), message: failure.message,
                                      symbol: "lock.shield")
                Button("stats.error.retry") { Task { await model.loadSelection() } }.foregroundStyle(.primary)
                    .accessibilityIdentifier("statistics.retry")
            }
        } else {
            ProgressView(String(localized: "stats.server.checkingRole", defaultValue: "Checking server permissions…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func serverPage(_ model: StatisticsViewModel) -> some View {
        #if os(tvOS)
        TVSettingsPage(title: Text("settings.stats.title")) { serverContent(model) }
        #else
        ScrollView {
            serverContent(model)
                .padding(sizeClass == .compact ? 16 : 22)
                .frame(maxWidth: 1180)
                .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.top)
        .overlay {
            if showsInitialLoading(model) {
                ProgressView().accessibilityIdentifier("statistics.loading")
            }
        }
        .id(model.section)
        .accessibilityIdentifier("statistics.page")
        .navigationTitle("settings.stats.title")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #endif
    }

    private func showsInitialLoading(_ model: StatisticsViewModel) -> Bool {
        guard model.role == .administrator, model.isLoading else { return false }
        switch model.section {
        case .live: return model.streams == nil
        case .history: return model.displayedObservedHistory == nil && model.report == nil
        case .activity: return model.activityDashboard == nil && model.report == nil
        case .users: return model.usersDashboard == nil && model.report == nil
        case .traffic: return model.trafficDashboard == nil
        case .downloads: return model.downloadEvents.isEmpty
        case .library: return model.library == nil && model.libraryHistory?.points.isEmpty != false
        case .personal: return false
        }
    }

    private func serverContent(_ model: StatisticsViewModel) -> some View {
        let personal = model.role == .viewer || model.section == .personal
        return VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                if model.role == .administrator {
                    sectionPicker(model)
                } else {
                    Text(StatisticsSection.personal.title).font(.title2.weight(.heavy))
                        .accessibilityAddTraits(.isHeader)
                }
                Spacer(minLength: 0)
                if personal {
                    if let rank = model.personalPodiumRank { StatisticsTrophy(rank: rank) }
                    StatisticsRefreshButton(model: model) {
                        model.clearPersonalCoverage()
                        personalRefresh += 1
                    }
                } else if model.section != .history {
                    StatisticsRefreshButton(model: model)
                }
            }
            if personal {
                WatchStatsView(statistics: model, isSessionCurrent: sessionIsCurrent, openSession: openHistory)
                    .id(personalRefresh)
            } else {
                administrativeContent(model)
            }
        }
    }

    private func administrativeContent(_ model: StatisticsViewModel) -> some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 18) {
            if model.section == .history {
                let legacy = model.observedAvailable == false
                StatisticsHistoryControls(range: $model.range, selection: legacy ? $legacyFilters : $model.historyFilters,
                    users: model.users, clients: model.historyClients,
                    allowsCustomClient: !legacy, refreshModel: model)
            } else if [.activity, .users, .traffic].contains(model.section) {
                periodControls(model)
            }
            if model.dashboardNeedsUpdate {
                StatisticsUnavailable(title: model.section.title,
                    message: String(localized: "stats.dashboard.historyUpgrade", defaultValue:
                        "A newer Mediaflow plugin is needed to show the full playback history in this report."))
            }
            if let failure = model.failure {
                StatisticsPanel(title: model.section.title, symbol: "exclamationmark.triangle") {
                    StatisticsNotice(text: failure.message)
                    if failure != .futurePeriod {
                        Button("stats.error.retry") { Task { await model.loadSelection() } }.foregroundStyle(.primary)
                    }
                }
            }
            #if os(tvOS)
            if showsInitialLoading(model) {
                ProgressView().frame(maxWidth: .infinity, minHeight: 420).accessibilityIdentifier("statistics.loading")
            }
            #endif
            if model.failure == nil || model.section == .live && model.streams != nil
                || model.section == .history && model.observedAvailable == true
                || model.section == .users && model.usersDashboard != nil
                || model.section == .traffic && model.trafficDashboard != nil
                || model.section == .downloads && !model.downloadEvents.isEmpty
                || model.section == .library && (model.library != nil || model.libraryHistory?.points.isEmpty == false) {
                sectionContent(model)
            }
        }
    }

    private func sectionPicker(_ model: StatisticsViewModel) -> some View {
        @Bindable var model = model
        return HStack(spacing: 9) {
            Menu {
                Picker("stats.server.section", selection: $model.section) {
                    ForEach(StatisticsSection.allCases) { section in
                        if section == .traffic {
                            Label(section.title, systemImage: "arrow.up.arrow.down.circle").tag(section)
                                .accessibilityIdentifier("statistics.section.\(section.rawValue)")
                        } else {
                            Text(section.title).tag(section)
                                .accessibilityIdentifier("statistics.section.\(section.rawValue)")
                        }
                    }
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: 7) {
                    Text(model.section.title)
                        .font(.title2.weight(.heavy))
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        .allowsTightening(true)
                    Image(systemName: "chevron.down").font(.subheadline.bold()).foregroundStyle(.secondary)
                }
                .foregroundStyle(.primary)
                .contentShape(Rectangle())
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
            #if !os(tvOS)
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            #endif
            .accessibilityLabel(Text("stats.server.section"))
            .accessibilityValue(model.section.title)
            .accessibilityIdentifier("statistics.section.menu")
            Image(systemName: "checkmark.shield.fill")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text("stats.server.administrator"))
                .help(Text("stats.server.administrator"))
        }
    }

    private func periodControls(_ model: StatisticsViewModel) -> some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 12) {
            StatisticsPeriodPicker(range: $model.range)
            if model.report != nil, [.activity, .users].contains(model.section) {
                StatisticsNotice(text: String(localized: "stats.period.serverClock", defaultValue:
                    "Dates and hours use Playback Reporting's server clock. Its time zone is not provided. Periods select sessions by their recorded start date."))
            }
        }
    }

    @ViewBuilder
    private func sectionContent(_ model: StatisticsViewModel) -> some View {
        switch model.section {
        case .live: StatisticsLiveView(model: model, openMap: { showingMap = true }) { selectedLiveSession = $0 }
        case .history:
            if model.observedAvailable == true {
                StatisticsObservedHistoryView(model: model, personal: false, openSession: openHistory)
            } else {
                StatisticsHistoryView(model: model, openSession: openHistory, filters: legacyFilters)
            }
        case .activity:
            if let activity = model.activityDashboard { StatisticsDashboardActivityView(model: model, page: activity) }
            else { StatisticsActivityView(model: model, report: model.report) }
        case .users: StatisticsUsersView(model: model)
        case .traffic:
            if let traffic = model.trafficDashboard {
                StatisticsDashboardTrafficView(page: traffic, admin: model)
            } else if !model.isLoading {
                StatisticsTrafficView(streams: model.streams)
            }
        case .downloads: StatisticsDownloadsView(model: model)
        case .library: StatisticsLibraryView(model: model)
        case .personal: EmptyView()
        }
    }
}

struct StatisticsPeriodPicker: View {
    @Binding var range: StatisticsRange
    var showsPeriod = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showsPeriod {
                StatisticsPeriodMenu(period: $range.period)
            }
            if range.period == .custom {
                #if os(tvOS)
                StatisticsTVDateRange(range: $range)
                #else
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { datePickers }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 8) { datePickers }
                }
                #endif
            }
        }
    }

    #if !os(tvOS)
    @ViewBuilder private var datePickers: some View {
        StatisticsDateField(title: "stats.period.from", selection: Binding(get: { range.start }, set: {
            range.start = $0
            if range.end < $0 { range.end = $0 }
        }), minimum: .distantPast)
        StatisticsDateField(title: "stats.period.to", selection: $range.end, minimum: range.start)
    }
    #endif
}

#if !os(tvOS)
private struct StatisticsDateField: View {
    let title: LocalizedStringKey
    @Binding var selection: Date
    let minimum: Date
    @State private var choosing = false

    var body: some View {
        Button { choosing = true } label: {
            HStack(spacing: 7) {
                Text(title).foregroundStyle(.secondary)
                Text(selection, format: .dateTime.day(.twoDigits).month(.twoDigits).year())
                    .monospacedDigit()
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 4)
            .padding(.vertical, 3)
        }
        .buttonStyle(.glass)
        .foregroundStyle(.primary)
        .accessibilityLabel(Text(title))
        .accessibilityValue(selection.formatted(date: .long, time: .omitted))
        .popover(isPresented: $choosing) {
            DatePicker(title, selection: $selection, in: minimum..., displayedComponents: .date)
                .labelsHidden()
                .datePickerStyle(.graphical)
                .padding()
                .frame(minWidth: 310)
                #if os(iOS)
                .presentationCompactAdaptation(.popover)
                #endif
                .onChange(of: selection) { choosing = false }
        }
    }
}
#endif

#if os(tvOS)
/// DatePicker is unavailable on tvOS. Native menus provide the same inclusive date range with
/// remote focus and no keyboard-only date entry.
private struct StatisticsTVDateRange: View {
    @Binding var range: StatisticsRange
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            dateMenus("stats.period.from", date: $range.start)
            dateMenus("stats.period.to", date: $range.end)
        }
    }
    private func dateMenus(_ title: LocalizedStringKey, date: Binding<Date>) -> some View {
        let calendar = Calendar(identifier: .gregorian)
        let year = calendar.component(.year, from: date.wrappedValue)
        return HStack {
            Text(title).frame(minWidth: 80, alignment: .leading)
            ForEach([Calendar.Component.day, .month, .year], id: \.self) { component in
                let value = calendar.component(component, from: date.wrappedValue)
                Menu(String(value)) {
                    let values = component == .year ? Array((min(2000, year)...max(year, calendar.component(.year, from: .now))))
                        : component == .month ? Array(1...12) : Array(calendar.range(of: .day, in: .month, for: date.wrappedValue) ?? 1..<29)
                    ForEach(values, id: \.self) { option in
                        Button(String(option)) {
                            var parts = calendar.dateComponents([.year, .month, .day], from: date.wrappedValue)
                            parts.setValue(option, for: component)
                            date.wrappedValue = calendar.date(from: parts) ?? date.wrappedValue
                        }
                    }
                }
            }
        }
    }
}
#endif
