import SwiftUI

/// Shared destination for every Statistics entry. Replacing the complete subtree immediately
/// drops the previous profile's rows, filters, selection and pending requests.
struct StatisticsView: View {
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies

    var body: some View {
        if let identity = StatisticsIdentity(appState: appState, dependencies: dependencies),
           let server = appState.activeServer {
            StatisticsSessionView(identity: identity, serverName: server.name)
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
        profile = ProfileRef(serverID: server.id, userID: user.id)
        credentialGeneration = dependencies.jellyfinCredentialGeneration
        serverSwitch = appState.serverDidSwitch
    }

    func isCurrent(appState: AppState, dependencies: DependencyContainer) -> Bool {
        self == StatisticsIdentity(appState: appState, dependencies: dependencies)
            && dependencies.isActiveProfile(profile)
    }
}

private struct StatisticsLoadKey: Hashable {
    let section: StatisticsSection
    let range: StatisticsRange
    let personalRange: StatisticsRange
    let historyFilters: StatisticsObservedHistoryFilters
    let personalFilters: StatisticsObservedHistoryFilters
    let active: Bool
}

private struct StatisticsSessionView: View {
    let identity: StatisticsIdentity
    let serverName: String
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var model: StatisticsViewModel?
    @State private var selectedLiveSession: StatisticsLivePlaybackTarget?
    @State private var initialRange = StatisticsRange(period: .all)

    var body: some View {
        Group {
            if let model {
                switch model.role {
                case .viewer: WatchStatsView(statistics: model, isSessionCurrent: sessionIsCurrent)
                case .administrator:
                    if model.section == .personal {
                        VStack(spacing: 0) {
                            sectionPicker(model).padding(.horizontal).padding(.vertical, 8)
                            WatchStatsView(statistics: model, isSessionCurrent: sessionIsCurrent)
                        }
                    } else {
                        serverPage(model)
                    }
                case .checking, .denied:
                    status(model)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background { pageBackground.ignoresSafeArea() }
        .detailDestination(item: $selectedLiveSession) { target in
            if let model { StatisticsLiveSessionView(model: model, target: target, serverName: serverName) }
        }
        .task(id: StatisticsLoadKey(section: model?.section ?? .live, range: model?.range ?? initialRange,
                                    personalRange: model?.personalRange ?? initialRange,
                                    historyFilters: model?.historyFilters ?? .init(), personalFilters: model?.personalFilters ?? .init(),
                                    active: scenePhase == .active)) {
            guard scenePhase == .active else { model?.invalidate(); return }
            let vm: StatisticsViewModel
            if let model { vm = model } else {
                let service = JellyfinStatisticsService(client: dependencies.jellyfinClient, profile: identity.profile,
                                                       isCurrent: sessionIsCurrent)
                vm = StatisticsViewModel(service: service)
                vm.range = initialRange
                vm.personalRange = initialRange
                model = vm
            }
            await vm.loadSelection()
            while !Task.isCancelled, vm.role == .administrator, vm.section == .live {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard vm.role == .administrator, vm.section == .live, !Task.isCancelled else { return }
                await vm.loadSelection()
            }
        }
        .onDisappear { model?.invalidate() }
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
                .padding(22)
                .frame(maxWidth: 1180)
                .frame(maxWidth: .infinity)
        }
        .navigationTitle("settings.stats.title")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #endif
    }

    private func serverContent(_ model: StatisticsViewModel) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(serverName).font(.title2.bold())
                    Label("stats.server.administrator", systemImage: "person.badge.shield.checkmark")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Button { Task { await model.loadSelection() } } label: {
                    Label("common.refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                        #if os(tvOS)
                        .tvIconButtonFace(diameter: 58)
                        #endif
                }
                #if os(tvOS)
                .tvIconButtonStyle()
                #else
                .foregroundStyle(.primary)
                .buttonStyle(.glass)
                #endif
                .disabled(model.isLoading)
                .accessibilityIdentifier("statistics.refresh")
            }
            sectionPicker(model)
            if [.history, .activity, .users, .traffic].contains(model.section) { periodControls(model) }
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
            if model.isLoading { ProgressView().frame(maxWidth: .infinity).accessibilityIdentifier("statistics.loading") }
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

    @ViewBuilder private func sectionPicker(_ model: StatisticsViewModel) -> some View {
        #if os(iOS)
        if sizeClass == .compact {
            @Bindable var model = model
            Picker("stats.server.section", selection: $model.section) {
                ForEach(StatisticsSection.allCases) { section in
                    Text(section.title).tag(section)
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("statistics.section.menu")
        } else {
            sectionTabs(model)
        }
        #else
        sectionTabs(model)
        #endif
    }

    private func sectionTabs(_ model: StatisticsViewModel) -> some View {
        @Bindable var model = model
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(StatisticsSection.allCases) { section in
                    Button { model.section = section } label: {
                        Text(section.title).font(.subheadline.weight(model.section == section ? .bold : .regular))
                    }
                    .buttonStyle(.bordered)
                    .tint(model.section == section ? .primary : .secondary)
                    .accessibilityAddTraits(model.section == section ? .isSelected : [])
                    .accessibilityIdentifier("statistics.section.\(section.rawValue)")
                }
            }
            .padding(.vertical, 4)
        }
        .scrollClipDisabled()
    }

    private func periodControls(_ model: StatisticsViewModel) -> some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: 12) {
            StatisticsPeriodPicker(range: $model.range)
            if model.report != nil, [.history, .activity, .users].contains(model.section) {
                StatisticsNotice(text: String(localized: "stats.period.serverClock", defaultValue:
                    "Dates and hours use Playback Reporting's server clock. Its time zone is not provided. Periods select sessions by their recorded start date."))
            }
        }
    }

    @ViewBuilder
    private func sectionContent(_ model: StatisticsViewModel) -> some View {
        switch model.section {
        case .live: StatisticsLiveView(model: model) { selectedLiveSession = $0 }
        case .history:
            if model.observedAvailable == true {
                StatisticsObservedHistoryView(model: model, personal: false)
            } else {
                StatisticsHistoryView(model: model)
            }
        case .activity:
            if let activity = model.activityDashboard { StatisticsDashboardActivityView(page: activity) }
            else { StatisticsActivityView(report: model.report) }
        case .users: StatisticsUsersView(model: model)
        case .traffic:
            if let traffic = model.trafficDashboard {
                StatisticsDashboardTrafficView(page: traffic, isLoading: model.isLoading, userName: model.userName) {
                    Task { await model.loadMoreTrafficUsers() }
                }
            } else if !model.isLoading {
                StatisticsTrafficView(streams: model.streams)
            }
        case .downloads: StatisticsDownloadsView(model: model)
        case .library: StatisticsLibraryView(snapshot: model.library, history: model.libraryHistory)
        case .personal: EmptyView()
        }
    }
}

struct StatisticsPeriodPicker: View {
    @Binding var range: StatisticsRange

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("stats.period.title", selection: $range.period) {
                ForEach(StatisticsPeriod.allCases) { period in Text(period.title).tag(period) }
            }
            .pickerStyle(.menu)
            if range.period == .custom {
                #if os(tvOS)
                StatisticsTVDateRange(range: $range)
                #else
                ViewThatFits(in: .horizontal) {
                    HStack { datePickers }
                    VStack { datePickers }
                }
                #endif
            }
        }
    }

    #if !os(tvOS)
    @ViewBuilder private var datePickers: some View {
        DatePicker("stats.period.from", selection: $range.start, displayedComponents: .date)
        DatePicker("stats.period.to", selection: $range.end, in: range.start..., displayedComponents: .date)
    }
    #endif
}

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
