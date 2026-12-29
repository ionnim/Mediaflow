import SwiftUI

struct StatisticsCoverageView: View {
    let report: StatisticsPlaybackReport
    var body: some View {
        StatisticsPanel(title: String(localized: "stats.history.coverage", defaultValue: "Available history"), symbol: "calendar.badge.clock") {
            LabeledContent("stats.history.firstRecord", value: report.earliest ?? "—")
            LabeledContent("stats.history.lastRecord", value: report.latest ?? "—")
            StatisticsNotice(text: String(localized: "stats.history.coverageNote", defaultValue:
                "Source: Playback Reporting. First and last retained records are not a guarantee of continuous coverage. Collection gaps, ignored users, retention and history before installation cannot be reconstructed from this source."))
            if report.invalidDurations > 0 {
                Text("stats.history.invalidDurations \(report.invalidDurations)").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

struct StatisticsReportSummary: View {
    let report: StatisticsPlaybackReport
    var body: some View {
        if let total = report.total {
            StatisticsMetricGrid(metrics: [
                .init(title: String(localized: "stats.history.sessions", defaultValue: "Sessions"), value: String(total.sessions), symbol: "play.rectangle"),
                .init(title: String(localized: "stats.history.sourceHours", defaultValue: "Hours reported by source"), value: StatisticsFormatting.hours(total.seconds), symbol: "clock", tint: .blue),
                .init(title: String(localized: "stats.history.viewers", defaultValue: "Viewers in recorded sessions"), value: String(total.viewers), symbol: "person.2", tint: .pink),
                .init(title: String(localized: "stats.history.directShare", defaultValue: "Direct Play / all sessions"), value: StatisticsFormatting.percent(total.directRate), symbol: "checkmark.circle", tint: .mint)
            ])
        }
    }
}

struct StatisticsHistoryUserPicker: View {
    let users: [JellyfinUser]
    @Binding var selection: String
    @Environment(\.dependencies) private var dependencies
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                option(id: "", name: String(localized: "stats.filter.allUsers")) {
                    Image(systemName: "person.2.fill")
                        .foregroundStyle(.secondary)
                        #if os(tvOS)
                        .frame(width: 58, height: 58)
                        #else
                        .frame(width: 36, height: 36)
                        #endif
                        .background(.secondary.opacity(0.12), in: .circle)
                }
                ForEach(users) { user in
                    option(id: user.id, name: user.name) {
                        let url = dependencies.jellyfinImageService.userProfileImageURL(
                            userID: user.id, tag: user.primaryImageTag, allowMissingTag: true)
                        ProfileAvatar.statistics(name: user.name, url: url)
                    }
                }
            }
            .navigationTitle("stats.history.user")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            #if !os(tvOS)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") { dismiss() }.foregroundStyle(.primary)
                }
            }
            #endif
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #elseif os(macOS)
        .frame(minWidth: 340, minHeight: 380)
        #endif
    }

    private func option<Avatar: View>(id: String, name: String, @ViewBuilder avatar: () -> Avatar) -> some View {
        let selected = JellyfinStatisticsService.sameID(id, selection)
        return Button {
            selection = id
            dismiss()
        } label: {
            HStack(spacing: 12) {
                avatar()
                    .overlay {
                        if selected {
                            Circle().fill(Color.blue.opacity(0.66))
                                .overlay { Image(systemName: "checkmark").font(.body.bold()).foregroundStyle(.white) }
                        }
                    }
                    .accessibilityHidden(true)
                Text(name).fontWeight(selected ? .semibold : .regular)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundStyle(.primary)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct StatisticsHistoryControls: View {
    @Binding var range: StatisticsRange
    @Binding var selection: StatisticsObservedHistoryFilters
    let users: [JellyfinUser]?
    let clients: [String]
    var allowsCustomClient = false
    var refreshModel: StatisticsViewModel?
    @State private var choosingUser = false
    @State private var choices: Set<String> = []
    @State private var otherClient = false
    @State private var customClient = ""
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var activeFilters: [String] {
        let user = users?.first { JellyfinStatisticsService.sameID($0.id, selection.userID) }?.name
        let method = StatisticsPlaybackMethod(rawValue: selection.method)?.title
        return [user, selection.client, method].compactMap { $0 }.filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                if sizeClass != .compact {
                    HStack(spacing: 10) { period; filters; sort; refresh }
                        .fixedSize(horizontal: true, vertical: false)
                }
                HStack(spacing: 8) { period.labelStyle(.titleOnly); filters; sort.labelStyle(.iconOnly); refresh }
                    .fixedSize(horizontal: true, vertical: false)
                HStack(spacing: 8) { period.labelStyle(.titleOnly); filters.labelStyle(.iconOnly); sort.labelStyle(.iconOnly); refresh }
                    .fixedSize(horizontal: true, vertical: false)
                HStack(spacing: 8) { period; filters; sort; refresh }.labelStyle(.iconOnly)
            }
            if range.period == .custom {
                StatisticsPeriodPicker(range: $range, showsPeriod: false)
            }
            if !activeFilters.isEmpty {
                HStack {
                    Text(activeFilters.joined(separator: " · ")).font(.subheadline)
                    Spacer(minLength: 4)
                    Button {
                        selection = .init(sort: selection.sort)
                    } label: {
                        Label("library.filter.clearAll", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                    }
                    .foregroundStyle(.secondary)
                }
            }
        }
        .onChange(of: clients, initial: true) { _, names in
            choices.formUnion(names.filter { !$0.isEmpty })
        }
        .sheet(isPresented: $choosingUser) {
            if let users, refreshModel?.role == .administrator, refreshModel?.requiresRevalidation != true {
                StatisticsHistoryUserPicker(users: users, selection: $selection.userID)
            } else {
                ProgressView()
            }
        }
        .alert("stats.observed.clientFilter", isPresented: $otherClient) {
            TextField("stats.live.client", text: $customClient)
            Button("common.done") { selection.client = customClient.trimmingCharacters(in: .whitespacesAndNewlines) }
            Button("common.cancel", role: .cancel) {}
        }
    }

    @ViewBuilder private var refresh: some View {
        if let refreshModel { StatisticsRefreshButton(model: refreshModel) }
    }

    private var period: some View {
        StatisticsPeriodMenu(period: $range.period)
            .accessibilityIdentifier("statistics.history.period")
    }

    private var filters: some View {
        statisticsGlassMenu(selected: !activeFilters.isEmpty) {
            if let users {
                Button { choosingUser = true } label: {
                    Label("stats.history.user", systemImage: selection.userID.isEmpty ? "person" : "person.fill.checkmark")
                }
                .disabled(users.isEmpty)
                .accessibilityIdentifier("statistics.history.chooseUser")
            }
            Menu("stats.live.client") {
                Picker("stats.live.client", selection: $selection.client) {
                    Text("stats.filter.allClients").tag("")
                    ForEach(choices.union([selection.client]).filter { !$0.isEmpty }.sorted(), id: \.self) {
                        Text($0).tag($0)
                    }
                }
                .pickerStyle(.inline)
                if allowsCustomClient {
                    Button("stats.observed.clientFilter") {
                        customClient = selection.client
                        otherClient = true
                    }
                }
            }
            Picker("stats.history.method", selection: $selection.method) {
                Text("stats.filter.allMethods").tag("")
                ForEach(StatisticsPlaybackMethod.allCases) { Text($0.title).tag($0.rawValue) }
            }
            .pickerStyle(.menu)
            if !activeFilters.isEmpty {
                Button("library.filter.clearAll") { selection = .init(sort: selection.sort) }
            }
        } label: {
            Label("library.mobile.filters", systemImage: "line.3.horizontal.decrease")
        }
        .accessibilityIdentifier("statistics.history.filters")
    }

    private var sort: some View {
        statisticsGlassMenu(selected: selection.sort != .newest) {
            Picker("stats.sort.titleLabel", selection: $selection.sort) {
                ForEach(StatisticsHistorySort.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            Label(selection.sort.title, systemImage: "arrow.up.arrow.down")
        }
        .accessibilityLabel(Text("stats.sort.titleLabel"))
        .accessibilityValue(selection.sort.title)
        .accessibilityIdentifier("statistics.history.sort")
    }
}

struct StatisticsHistoryView: View {
    @Bindable var model: StatisticsViewModel
    let openSession: (StatisticsHistorySelection) -> Void
    let filters: StatisticsObservedHistoryFilters

    var body: some View {
        if let report = model.report {
            VStack(alignment: .leading, spacing: 18) {
                StatisticsReportSummary(report: report)
                Text("stats.history.loaded \(model.historyRows.count) \(report.total?.sessions ?? 0)")
                    .font(.footnote).foregroundStyle(.secondary)
                let matches = filtered.map { StatisticsSessionHistoryRow($0, viewer: model.userName($0.userID)) }
                if matches.isEmpty {
                    StatisticsUnavailable(title: String(localized: "stats.history.empty", defaultValue: "No matching sessions"),
                        message: String(localized: "stats.history.emptyNote", defaultValue: "Try another period or filter, or load older records."))
                } else {
                    StatisticsHistoryRows(model: model, sessions: matches, personal: false, openSession: openSession)
                }
                if model.historyHasMore {
                    StatisticsLoadMore(isLoading: model.isLoading) { await model.loadMoreHistory() }
                        .accessibilityIdentifier("statistics.history.loadMore")
                }
            }
        }
    }

    private var filtered: [StatisticsHistoryRow] {
        model.historyRows.filter { row in
            (filters.userID.isEmpty || JellyfinStatisticsService.sameID(row.userID, filters.userID))
                && (filters.client.isEmpty || row.client == filters.client)
                && (filters.method.isEmpty || row.method.rawValue == filters.method)
        }.sorted { a, b in
            switch filters.sort {
            case .newest: (a.serverDate, a.id) > (b.serverDate, b.id)
            case .oldest: (a.serverDate, a.id) < (b.serverDate, b.id)
            case .duration: a.duration == b.duration ? a.id > b.id : (a.duration ?? -1) > (b.duration ?? -1)
            case .title: a.title == b.title ? a.id > b.id : a.title.localizedStandardCompare(b.title) == .orderedAscending
            }
        }
    }
}

struct StatisticsShowMore: View {
    static let previewCount = 5
    @Binding var expanded: Bool
    var body: some View {
        Button {
            expanded.toggle()
        } label: {
            Label(expanded ? LocalizedStringKey("queue.collapse") : "stats.personal.more",
                  systemImage: expanded ? "chevron.up" : "chevron.down")
                .font(.subheadline.weight(.semibold))
        }
        .buttonStyle(.glass)
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity)
    }
}

struct StatisticsObservedHistoryView: View {
    @State private var showAll = false
    @Bindable var model: StatisticsViewModel
    let personal: Bool
    let openSession: (StatisticsHistorySelection) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if personal {
                StatisticsHeading(title: String(localized: "stats.observed.personalTitle"),
                                  symbol: "clock.arrow.circlepath", tint: .blue)
            }
            if model.observedAvailable == true {
                let sessions = model.sessionHistoryRows
                if personal {
                    StatisticsHistoryControls(range: $model.personalRange, selection: $model.personalFilters,
                                              users: nil, clients: sessions.compactMap(\.client), allowsCustomClient: true)
                }
                if let page = model.displayedObservedHistory {
                    summary(page, sessions: sessions)
                    results(sessions)
                }
            } else if personal, model.observedAvailable == false, model.failure == nil {
                StatisticsNotice(text: String(localized: "stats.observed.missing", defaultValue:
                    "Personal session history is available on servers with the Mediaflow Statistics plugin."))
            }
            if personal, let failure = model.failure {
                StatisticsNotice(text: failure.message, symbol: "exclamationmark.triangle")
                if failure != .futurePeriod {
                    Button("stats.error.retry") { Task { await model.loadSelection() } }.foregroundStyle(.primary)
                }
            }
            if personal, model.isLoading, model.displayedObservedHistory == nil {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .onChange(of: model.selection) { showAll = false }
    }

    private func summary(_ page: StatisticsObservedHistoryPage, sessions: [StatisticsSessionHistoryRow]) -> some View {
        let legacy = model.displayedArchive == nil ? [] : sessions.filter { $0.id.hasPrefix("imported:") }
        let additionalTime = legacy.compactMap(\.duration).reduce(nil as Int64?, StatisticsFormatting.combine)
        let duration = StatisticsFormatting.combine((page.nativeSessions ?? page.totalSessions) > 0 ? page.activeSeconds : nil,
                                                     page.historicalSeconds ?? additionalTime)
        return VStack(alignment: .leading, spacing: 10) {
            StatisticsMetricGrid(metrics: [
                .init(title: String(localized: "stats.history.sessions", defaultValue: "Sessions"),
                      value: (page.totalSessions + legacy.count).formatted(), symbol: "play.rectangle"),
                .init(title: String(localized: "stats.history.viewingTime", defaultValue: "Viewing time"),
                      value: StatisticsFormatting.duration(duration == 0 && page.totalSessions > 0 ? nil : duration), symbol: "clock", tint: .blue)
            ])
            if model.displayedArchive?.canLoadMore == true {
                StatisticsNotice(text: String(localized: "stats.history.progressiveTotals", defaultValue:
                    "On this server, the totals are updated as more history is loaded."))
            }
        }
    }

    @ViewBuilder private func results(_ sessions: [StatisticsSessionHistoryRow]) -> some View {
        if sessions.isEmpty {
            StatisticsUnavailable(title: String(localized: "stats.history.empty", defaultValue: "No matching sessions"),
                message: String(localized: "stats.observed.emptyNote", defaultValue: "Try another period or filter and check when collection began."))
        } else {
            let visible = personal && !showAll ? Array(sessions.prefix(StatisticsShowMore.previewCount)) : sessions
            StatisticsHistoryRows(model: model, sessions: visible, personal: personal, openSession: openSession)
            if personal && sessions.count > StatisticsShowMore.previewCount { StatisticsShowMore(expanded: $showAll) }
        }
        if model.archiveLoadFailed {
            StatisticsNotice(text: String(localized: "stats.history.moreFailed", defaultValue:
                "Some sessions could not be loaded."), symbol: "exclamationmark.triangle")
            if model.displayedArchive == nil {
                Button("stats.error.retry") { Task { await model.loadSelection() } }
                    .foregroundStyle(.primary).disabled(model.isLoading)
            }
        }
        if model.sessionHistoryHasMore && (!personal || showAll || sessions.count <= StatisticsShowMore.previewCount) {
            StatisticsLoadMore(isLoading: model.isLoading) { await model.loadMoreSessionHistory() }
                .accessibilityIdentifier("statistics.history.loadMore")
        }
    }

}

struct StatisticsHistorySelection: Identifiable, Hashable {
    let row: StatisticsSessionHistoryRow
    let item: StatisticsSessionItem?
    let poster: URL?
    let personal: Bool

    var id: String { row.id }
    var title: String { item?.title ?? row.title ?? String(localized: "stats.history.unknownTitle") }
    var viewer: String? { personal ? nil : row.viewer }
    var isEpisode: Bool { item?.isEpisode ?? (row.itemType?.lowercased() == "episode") }
}

private struct StatisticsHistoryRows: View {
    let model: StatisticsViewModel
    let sessions: [StatisticsSessionHistoryRow]
    let personal: Bool
    let openSession: (StatisticsHistorySelection) -> Void

    var body: some View {
        let saved = model.displayedArchive?.posters ?? [:]
        let ids = sessions.map(\.itemID).filter { saved[statisticsPosterKey($0)] == nil }
        StatisticsSessionArtwork(model: model, itemIDs: ids) { items in
            StatisticsRows(items: sessions.filter { items[statisticsPosterKey($0.itemID)]?.isMusic != true }) { row in
                let key = statisticsPosterKey(row.itemID)
                let item = items[key]
                let selection = StatisticsHistorySelection(row: row, item: item,
                    poster: item?.poster ?? saved[key], personal: personal)
                Button { openSession(selection) } label: {
                    StatisticsHistoryCard(selection: selection)
                }
                #if os(tvOS)
                .buttonStyle(.card)
                #else
                .buttonStyle(.plain)
                #endif
                .accessibilityIdentifier("statistics.history.session.\(row.id)")
            }
        }
    }
}

private struct StatisticsHistoryCard: View {
    let selection: StatisticsHistorySelection
    private var row: StatisticsSessionHistoryRow { selection.row }
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        StatisticsMediaRow(poster: selection.poster) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
            layout {
                HStack(spacing: 5) {
                    Image(systemName: selection.isEpisode ? "tv" : "film")
                        .font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(selection.title).font(.subheadline.weight(.semibold))
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    if row.isEstimated {
                        Text("≈ " + StatisticsFormatting.duration(row.duration))
                            .accessibilityLabel(Text("stats.history.estimatedTime"))
                            .accessibilityValue(StatisticsFormatting.duration(row.duration))
                    } else if let elapsed = row.elapsedSeconds {
                        Label(StatisticsFormatting.duration(elapsed), systemImage: "timer")
                            .accessibilityLabel(Text("stats.history.elapsed"))
                            .accessibilityValue(StatisticsFormatting.duration(elapsed))
                    } else if row.duration == nil && row.observation?.lastReportPaused == true {
                        Label("stats.live.paused", systemImage: "pause.circle")
                            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    } else {
                        Text(StatisticsFormatting.duration(row.duration))
                    }
                }
                .font(.subheadline.weight(.semibold)).monospacedDigit().layoutPriority(1)
            }
            let client = [selection.viewer, row.client ?? row.device].compactMap { $0 }.joined(separator: " · ")
            layout {
                Text(selection.item?.subtitle ?? client).lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(shortDate).monospacedDigit().layoutPriority(1)
            }
            .font(.caption).foregroundStyle(.secondary)
            if selection.item?.subtitle != nil, !client.isEmpty {
                Text(client).font(.caption).foregroundStyle(.secondary).lineLimit(typeSize.isAccessibilitySize ? nil : 1)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { method; progress }
                VStack(alignment: .leading, spacing: 5) { method; progress }
            }
            .font(.caption)
        }
    }

    private var shortDate: String {
        guard let start = row.started else { return row.startedLabel }
        let calendar = Calendar.current
        let date: String
        if calendar.isDateInToday(start) || calendar.isDateInYesterday(start) {
            date = start.formatted(Date.RelativeFormatStyle(allowedFields: [.day], presentation: .named))
        } else if calendar.isDate(start, equalTo: .now, toGranularity: .year) {
            date = start.formatted(.dateTime.day().month(.abbreviated))
        } else {
            date = start.formatted(date: .numeric, time: .omitted)
        }
        return date + " " + start.formatted(date: .omitted, time: .shortened)
    }

    private var method: some View {
        Label(row.method.title, systemImage: row.method.symbol)
            .fontWeight(.semibold)
            .foregroundStyle(row.method.tint.color(in: colorScheme))
            .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
    }

    private var progress: some View {
        HStack(spacing: 6) {
            if let progress = row.progress {
                StatisticsMeter(fraction: progress, color: StatisticsTint.blue.color(in: colorScheme))
                    .frame(minWidth: 34, maxHeight: 5)
                Text(StatisticsFormatting.percent(progress)).monospacedDigit().fixedSize()
            } else {
                Spacer(minLength: 0)
            }
            if row.isIncomplete {
                Image(systemName: "clock.badge.questionmark").accessibilityLabel(Text("stats.observed.incomplete"))
            }
            Image(systemName: "chevron.forward").fontWeight(.semibold).accessibilityHidden(true)
        }
        .foregroundStyle(.secondary)
    }
}

/// A past session is a read-only snapshot. Never join it to a currently playing
/// session or substitute today's file metadata for missing playback measurements.
struct StatisticsHistoryDetails: View {
    let selection: StatisticsHistorySelection
    let model: StatisticsViewModel
    let serverName: String
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dependencies) private var dependencies
    @State private var allowed: Bool?
    @State private var failed = false
    @State private var retry = 0

    private var row: StatisticsSessionHistoryRow { selection.row }

    private var avatar: ProfileAvatar? {
        guard let viewer = selection.viewer else { return nil }
        let url = row.observation?.userId.flatMap { id -> URL? in
            guard DeepLinkRoute.isItemID(id) else { return nil }
            return dependencies.jellyfinImageService.userProfileImageURL(userID: id, tag: nil, allowMissingTag: true)
        }
        return .statistics(name: viewer, url: url)
    }

    var body: some View {
        Group {
            #if os(tvOS)
            TVSettingsPage(title: Text("stats.live.sessionDetails")) { content }
            #else
            ScrollView {
                content.padding(18).frame(maxWidth: 860).frame(maxWidth: .infinity)
            }
            .navigationTitle("stats.live.sessionDetails")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            #endif
        }
        .background { pageBackground.ignoresSafeArea() }
        .onChange(of: scenePhase) { _, phase in if phase == .background { allowed = nil } }
        .task(id: scenePhase == .background ? nil : retry) {
            guard scenePhase != .background else { return }
            failed = false
            do {
                let access = try await model.canReadHistory(personal: selection.personal)
                try Task.checkCancellation()
                allowed = access
            } catch is CancellationError {
                return
            } catch let error as APIError where error.isUnauthorized {
                if !Task.isCancelled { allowed = false }
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
        }
    }

    @ViewBuilder private var content: some View {
        if allowed == true && scenePhase != .background {
            VStack(alignment: .leading, spacing: 18) {
                StatisticsPanel(title: selection.viewer ?? String(localized: "stats.history.content"),
                                symbol: "film", tint: .blue, avatar: avatar) {
                    HStack(spacing: 16) {
                        StatisticsPoster(url: selection.poster, width: 84)
                        VStack(alignment: .leading, spacing: 7) {
                            Text(selection.title).font(.title2.bold())
                            if let subtitle = selection.item?.subtitle { Text(subtitle).foregroundStyle(.secondary) }
                            StatisticsMethodBadge(method: row.method)
                        }
                    }
                    if let progress = row.progress {
                        StatisticsMeter(fraction: progress, color: StatisticsTint.blue.color(in: colorScheme))
                        LabeledContent("stats.history.progress", value: StatisticsFormatting.percent(progress))
                    }
                }
                playback
                StatisticsPanel(title: String(localized: "stats.live.connection"), symbol: "server.rack", tint: .blue) {
                    LabeledContent("stats.live.server", value: serverName)
                    if let client = row.client { LabeledContent("stats.live.client", value: client) }
                    if let device = row.device { LabeledContent("stats.live.device", value: device) }
                    if let platform = row.observation?.platform { LabeledContent("stats.history.platform", value: platform) }
                }
                StatisticsPanel(title: String(localized: "stats.live.streamDetails"), symbol: "speedometer", tint: .mint) {
                    LabeledContent("stats.history.method") { StatisticsMethodBadge(method: row.method) }
                    if let data = row.observation {
                        if let quality = data.quality {
                            LabeledContent("library.mobile.quality", value: StatisticsFormatting.streamQuality(quality))
                        }
                        if let video = data.videoCodec { LabeledContent("stats.live.video", value: video.uppercased()) }
                        if let audio = data.audioCodec { LabeledContent("stats.live.audio", value: audio.uppercased()) }
                        if let bitrate = data.bitrate, bitrate > 0 {
                            LabeledContent("player.stats.bitrate", value: StatisticsFormatting.bitrate(bitrate))
                        }
                    }
                }
            }
            .accessibilityIdentifier("statistics.history.details")
        } else if allowed == false {
            ContentUnavailableView("stats.live.sessionDenied", systemImage: "lock.shield")
        } else if failed {
            VStack(spacing: 16) {
                Text("stats.server.connectionError")
                Button("stats.error.retry") { retry += 1 }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity)
        }
    }

    private var playback: some View {
        StatisticsPanel(title: String(localized: "stats.live.playback"), symbol: "clock", tint: .blue) {
            LabeledContent("stats.live.startedAt", value: row.startedLabel)
            if let end = row.endedAt {
                let date = ISODateParser.parse(end)?.formatted(date: .abbreviated, time: .shortened)
                LabeledContent("stats.observed.endedAt", value: date ?? end)
            }
            if row.isEstimated {
                LabeledContent("stats.history.estimatedTime", value: StatisticsFormatting.duration(row.duration))
                if let active = row.observation?.activeSeconds, active > 0 {
                    LabeledContent("stats.live.activeTime", value: StatisticsFormatting.duration(active))
                }
            } else {
                if let elapsed = row.elapsedSeconds {
                    LabeledContent("stats.history.elapsed", value: StatisticsFormatting.duration(elapsed))
                }
                if row.duration == nil && row.observation?.lastReportPaused == true {
                    StatisticsNotice(text: String(localized: "stats.history.pausedReport"))
                } else {
                    LabeledContent(row.observation?.activeSeconds == nil ? "stats.history.viewingTime" : "stats.live.activeTime",
                                   value: StatisticsFormatting.duration(row.duration))
                }
            }
            if let pause = row.observation?.pausedSeconds {
                LabeledContent("stats.live.paused", value: StatisticsFormatting.duration(pause))
            }
            if let position = row.observation?.positionTicks, position >= 0 {
                LabeledContent("stats.live.mediaPosition", value: StatisticsFormatting.duration(position / 10_000_000))
            }
            if let runtime = row.observation?.runtimeTicks, runtime > 0 {
                LabeledContent("stats.live.mediaDuration", value: StatisticsFormatting.duration(runtime / 10_000_000))
            }
            if row.observation?.reportedComplete == true {
                Label("stats.history.completionReported", systemImage: "checkmark.circle")
            }
            if row.isIncomplete { StatisticsNotice(text: String(localized: "stats.observed.incomplete")) }
        }
        .monospacedDigit()
    }
}

private struct StatisticsActivityClients<Row, Content: View>: View {
    let groups: StatisticsClientGroups<Row>
    @ViewBuilder let content: ([Row]) -> Content
    @State private var expanded = false

    var body: some View {
        content(expanded ? groups.primary + groups.remaining : groups.primary)
        if !groups.remaining.isEmpty {
            Button {
                expanded.toggle()
            } label: {
                Label(expanded ? "queue.collapse" : "home.showAll",
                      systemImage: expanded ? "chevron.up" : "ellipsis")
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 42, minHeight: 28)
            }
            .foregroundStyle(.primary)
            .buttonStyle(.glass)
            .accessibilityValue(groups.remaining.count.formatted())
            .accessibilityIdentifier("statistics.activity.clients.expand")
            .frame(maxWidth: .infinity)
        }
    }
}

private struct StatisticsRankedContent: View {
    struct Entry: Identifiable {
        let id: String
        let name: String?
        let sessions: Int
        let viewers: Int
        let seconds: Int64?
    }

    let model: StatisticsViewModel
    let entries: [Entry]

    var body: some View {
        if !entries.isEmpty {
            StatisticsPanel(title: String(localized: "stats.activity.content", defaultValue: "Content by sessions"),
                            symbol: "film.stack") {
                StatisticsSessionArtwork(model: model, itemIDs: entries.map(\.id)) { items in
                    let visible = entries.filter { items[statisticsPosterKey($0.id)]?.isMusic != true }
                    VStack(spacing: 0) {
                        ForEach(visible) { entry in
                            let item = items[statisticsPosterKey(entry.id)]
                            if entry.id != visible.first?.id { Divider() }
                            StatisticsMediaRow(poster: item?.poster) {
                                Text(item?.title ?? entry.name ?? String(localized: "stats.history.unknownTitle"))
                                    .font(.subheadline.weight(.semibold)).lineLimit(2)
                                if let subtitle = item?.subtitle {
                                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Text("stats.dashboard.titleTotals \(entry.sessions) \(entry.viewers)")
                                    .font(.caption).foregroundStyle(.secondary)
                                if let seconds = entry.seconds {
                                    Label(StatisticsFormatting.duration(seconds), systemImage: "clock")
                                        .font(.caption.monospacedDigit().weight(.medium))
                                }
                            }
                            #if os(tvOS)
                            .focusable()
                            #endif
                        }
                    }
                    .padding(.horizontal, -12)
                }
            }
        }
    }
}

struct StatisticsActivityView: View {
    let model: StatisticsViewModel
    let report: StatisticsPlaybackReport?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let report {
            VStack(alignment: .leading, spacing: 24) {
                StatisticsReportSummary(report: report)
                StatisticsPanel(title: String(localized: "stats.activity.days", defaultValue: "Sessions by start date")) {
                    StatisticsCountChart(values: report.rows("day").sorted { $0.key < $1.key }
                        .map { .init(name: $0.key, count: $0.sessions) }, dates: .day)
                }
                StatisticsPanelPair {
                    StatisticsPanel(title: String(localized: "stats.activity.weekdays", defaultValue: "Starts by weekday"),
                                    symbol: "calendar", tint: .blue) {
                        StatisticsCountChart(values: weekdayCounts(report), tint: .blue)
                    }
                    StatisticsPanel(title: String(localized: "stats.activity.hours", defaultValue: "Starts by hour"),
                                    symbol: "clock", tint: .mint) {
                        StatisticsCountChart(values: (0..<24).map { hour in
                            GenreCount(name: String(format: "%02d", hour), count: report.rows("hour").first { Int($0.key) == hour }?.sessions ?? 0)
                        }, tint: .mint, hourly: true)
                    }
                }
                StatisticsPanelPair {
                    StatisticsPanel(title: String(localized: "stats.activity.clients", defaultValue: "Clients and Direct Play"), symbol: "desktopcomputer") {
                        let clients = report.rows("client").sorted { $0.sessions > $1.sessions }
                        StatisticsActivityClients(groups: StatisticsClientGroups(clients, sessions: \.sessions)) { visible in
                            ForEach(visible) { row in
                                VStack(alignment: .leading, spacing: 7) {
                                    HStack { Text(row.label); Spacer(); Text(StatisticsFormatting.percent(row.directRate)).monospacedDigit() }
                                    if let direct = row.directRate {
                                        StatisticsMeter(fraction: direct, color: StatisticsTint.mint.color(in: colorScheme))
                                    }
                                    Text("stats.activity.clientSessions \(row.sessions) \(row.transcoded)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        StatisticsNotice(text: String(localized: "stats.activity.directDenominator", defaultValue:
                            "Direct Play divided by all recorded sessions for this client, including unknown methods. Direct Stream is shown separately from Direct Play."))
                    }
                    StatisticsPanel(title: String(localized: "stats.activity.methods", defaultValue: "Reported playback methods"), symbol: "arrow.triangle.2.circlepath") {
                        let rows = report.rows("method")
                        StatisticsRatioChart(slices: methodSlices(rows.map { ($0.key, $0.sessions) }))
                    }
                }
                StatisticsPanel(title: String(localized: "stats.activity.completion", defaultValue: "Views, completions and concurrent streams"), symbol: "checkmark.seal") {
                    StatisticsNotice(text: String(localized: "stats.activity.completionNote", defaultValue:
                        "This source stores sessions and durations, without position intervals or end timestamps. Started/partial/completed views and historical concurrency cannot be reliably calculated. Client–source-codec compatibility also needs continuous telemetry; transcode output codecs alone do not prove compatibility."))
                }
                let ranked = report.rows("content").sorted {
                    $0.sessions == $1.sessions ? $0.seconds > $1.seconds : $0.sessions > $1.sessions
                }
                StatisticsRankedContent(model: model, entries: ranked.prefix(20).map {
                    .init(id: $0.key, name: $0.label, sessions: $0.sessions, viewers: $0.viewers, seconds: $0.seconds)
                })
                StatisticsNotice(text: String(localized: "stats.activity.contentNote"))
                StatisticsCoverageView(report: report)
            }
        }
    }

    private func weekdayCounts(_ report: StatisticsPlaybackReport) -> [GenreCount] {
        let names = Calendar.current.shortStandaloneWeekdaySymbols
        return [1, 2, 3, 4, 5, 6, 0].map { day in
            GenreCount(name: names[day], count: report.rows("weekday").first { Int($0.key) == day }?.sessions ?? 0)
        }
    }
}

struct StatisticsDashboardActivityView: View {
    let model: StatisticsViewModel
    let page: StatisticsDashboardPage<StatisticsDashboardActivity>
    private var activity: StatisticsDashboardActivity { page.data }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            StatisticsDashboardSessionMetrics(totals: activity.sessionTotals)
            StatisticsNotice(text: String(localized: "stats.dashboard.sessionClock", defaultValue:
                "Activity uses UTC. Session starts are counted on their calendar date."))
            if activity.sessionTotals.undatedImportedSessions > 0 {
                Text("stats.dashboard.sessionsWithoutDate \(activity.sessionTotals.undatedImportedSessions)")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if activity.starts.isEmpty {
                StatisticsNotice(text: String(localized: "stats.dashboard.noStarts", defaultValue: "No dated session starts in this period."))
            } else {
                StatisticsPanel(title: timelineTitle) {
                    StatisticsCountChart(values: activity.starts.compactMap { point in
                        point.key.map { .init(name: $0, count: point.sessions) }
                    }, dates: page.bucket == .month ? .month : .day)
                }
                if !activity.patterns.isEmpty {
                    StatisticsPanel(title: String(localized: "stats.activity.heatmap", defaultValue: "Session starts by weekday and hour"),
                                    symbol: "calendar", tint: .violet) {
                        StatisticsActivityHeatmap(patterns: activity.patterns)
                    }
                }
                StatisticsPanelPair {
                    StatisticsPanel(title: String(localized: "stats.activity.weekdays", defaultValue: "Starts by weekday"), symbol: "calendar", tint: .blue) {
                        let labels = Calendar.current.shortStandaloneWeekdaySymbols
                        let days = groupedPatterns(by: \.weekday)
                        StatisticsCountChart(values: ((1...6).map { $0 } + [0]).map { day in
                            counts(labels[day], patterns: days[day] ?? [])
                        }, tint: .blue)
                    }
                    StatisticsPanel(title: String(localized: "stats.activity.hours", defaultValue: "Starts by hour"), symbol: "clock", tint: .blue) {
                        let hours = groupedPatterns(by: \.hour)
                        StatisticsCountChart(values: (0..<24).map { hour in
                            counts(String(format: "%02d", hour), patterns: hours[hour] ?? [])
                        }, tint: .blue, hourly: true)
                    }
                }
            }
            if !activity.clients.isEmpty || !activity.methods.isEmpty {
                StatisticsPanelPair {
                    if !activity.clients.isEmpty {
                        StatisticsPanel(title: String(localized: "stats.dashboard.clients", defaultValue: "Sessions by client"),
                                        symbol: "desktopcomputer", tint: .blue) {
                            let counts = activity.clients.map { GenreCount(name: $0.key ?? unavailable, count: $0.sessions) }
                            StatisticsActivityClients(groups: StatisticsClientGroups(counts, sessions: \.count)) { visible in
                                StatisticsDistribution(values: visible, limit: visible.count, tint: .blue)
                            }
                        }
                    }
                    StatisticsPanel(title: String(localized: "stats.activity.methods", defaultValue: "Reported playback methods"),
                                    symbol: "arrow.triangle.2.circlepath", tint: .mint) {
                        StatisticsRatioChart(slices: methodSlices(activity.methods.map { ($0.key, $0.sessions) }))
                    }
                }
            }
            if let qualities = activity.qualities, !qualities.isEmpty {
                StatisticsPanel(title: String(localized: "stats.activity.quality", defaultValue: "Reported video quality"),
                                symbol: "4k.tv", tint: .amber) {
                    let grouped = qualities.reduce(into: [String: Int]()) { counts, quality in
                        if let key = quality.key { counts[StatisticsFormatting.streamQuality(key), default: 0] += quality.sessions }
                    }
                    StatisticsDistribution(values: grouped.map { GenreCount(name: $0.key, count: $0.value) }
                        .sorted { first, second in
                            first.count == second.count ? first.name < second.name : first.count > second.count
                        }, tint: .amber)
                }
            }
            StatisticsPanel(title: String(localized: "stats.dashboard.observedPlayback", defaultValue: "Observed playback"),
                            symbol: "chart.xyaxis.line") {
                if (page.collectionCoveredMs ?? 0) > 0 || activity.sessionTotals.observedSessions > 0 {
                    let playback = activity.playback
                    StatisticsMetricGrid(metrics: [
                        .init(title: String(localized: "stats.dashboard.streamTime", defaultValue: "Active stream time"),
                              value: StatisticsFormatting.duration(playback.activeStreamMs / 1000), symbol: "clock", tint: .blue),
                        .init(title: String(localized: "stats.dashboard.concurrent", defaultValue: "Peak concurrent streams"),
                              value: playback.peakConcurrentStreams.formatted(), symbol: "person.2", tint: .pink),
                        .init(title: String(localized: "stats.dashboard.views", defaultValue: "Observed views"),
                              value: playback.observedViews.formatted(), symbol: "play.rectangle", tint: .violet)
                    ])
                    StatisticsRatioChart(slices: [
                        .init(name: String(localized: "stats.dashboard.completed", defaultValue: "Observed completed views"),
                              count: playback.completedViews, tint: .mint),
                        .init(name: String(localized: "stats.dashboard.partial", defaultValue: "Observed partial views"),
                              count: playback.partialViews, tint: .amber),
                        .init(name: String(localized: "stats.activity.otherOutcomes", defaultValue: "Outcome not confirmed"),
                              count: max(0, playback.observedViews - playback.completedViews - playback.partialViews), tint: .neutral)
                    ])
                } else {
                    StatisticsNotice(text: String(localized: "stats.dashboard.noCoverage", defaultValue:
                        "The Mediaflow collector has no coverage in this period."))
                }
                StatisticsNotice(text: String(localized: "stats.dashboard.observedNote", defaultValue:
                    "Stream time includes simultaneous streams. Concurrency and completion use verified Mediaflow playback intervals."))
            }
            StatisticsRankedContent(model: model, entries: activity.titles.map {
                .init(id: $0.itemId, name: $0.name, sessions: $0.observed + $0.imported,
                      viewers: $0.viewers, seconds: $0.viewingMs.map { $0 / 1000 })
            })
        }
    }

    private var timelineTitle: String {
        page.bucket == .month
            ? String(localized: "stats.dashboard.months", defaultValue: "Starts by month")
            : String(localized: "stats.activity.days", defaultValue: "Sessions by start date")
    }

    private var unavailable: String { String(localized: "stats.value.unavailable", defaultValue: "Not reported") }

    private func groupedPatterns(by path: KeyPath<StatisticsDashboardActivity.Pattern, Int>) -> [Int: [StatisticsDashboardActivity.Pattern]] {
        Dictionary(grouping: activity.patterns) { $0[keyPath: path] }
    }

    private func counts(_ name: String, patterns: [StatisticsDashboardActivity.Pattern]) -> GenreCount {
        .init(name: name, count: patterns.reduce(0) { $0 + $1.observed + $1.imported })
    }
}

private func methodSlices(_ rows: [(String?, Int)]) -> [StatisticsRatioChart.Slice] {
    let counts = rows.reduce(into: [StatisticsPlaybackMethod: Int]()) { counts, row in
        counts[StatisticsPlaybackMethod(row.0), default: 0] += row.1
    }
    return StatisticsPlaybackMethod.allCases.compactMap { method in
        guard let count = counts[method], count > 0 else { return nil }
        return .init(name: method.title, count: count, tint: method.tint)
    }
}

private struct StatisticsActivityHeatmap: View {
    let patterns: [StatisticsDashboardActivity.Pattern]
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .caption2) private var labelWidth: CGFloat = 34

    var body: some View {
        let names = Calendar.current.shortStandaloneWeekdaySymbols
        let weekdays = [1, 2, 3, 4, 5, 6, 0]
        let hours = (0..<24).map { String(format: "%02d", $0) }
        let validPatterns = patterns.filter { (0..<7).contains($0.weekday) && (0..<24).contains($0.hour) }
        let counts = validPatterns.reduce(into: [Int: Int]()) { counts, point in
            counts[point.weekday * 24 + point.hour, default: 0] += point.observed + point.imported
        }
        let peak = max(1, counts.values.max() ?? 1)
        let tint = StatisticsTint.violet.color(in: colorScheme)
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 4) {
                ForEach(weekdays, id: \.self) { weekday in
                    HStack(spacing: 3) {
                        Text(names[weekday])
                            .frame(width: labelWidth, alignment: .leading)
                            .accessibilityHidden(true)
                        ForEach(hours.indices, id: \.self) { hour in
                            let count = counts[weekday * 24 + hour, default: 0]
                            let color = count > 0 ? tint.opacity(0.24 + 0.76 * Double(count) / Double(peak))
                                : Color.primary.opacity(0.07)
                            RoundedRectangle(cornerRadius: 2)
                                .fill(color)
                                .frame(maxWidth: .infinity)
                                .frame(height: cellHeight)
                                .accessibilityElement()
                                .accessibilityLabel(names[weekday] + " · " + hours[hour] + ":00 UTC")
                                .accessibilityValue(count.formatted())
                        }
                    }
                    .accessibilityElement(children: .contain)
                }
                HStack(spacing: 3) {
                    Color.clear.frame(width: labelWidth, height: 1)
                    ForEach(Array(stride(from: 0, to: hours.count, by: 4)), id: \.self) { hour in
                        Text(hours[hour]).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .accessibilityHidden(true)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            HStack(spacing: 5) {
                Text("0")
                RoundedRectangle(cornerRadius: 2).fill(.primary.opacity(0.07)).frame(width: 14, height: 9)
                ForEach([0.36, 0.57, 0.78, 1.0], id: \.self) { opacity in
                    RoundedRectangle(cornerRadius: 2).fill(tint.opacity(opacity)).frame(width: 14, height: 9)
                }
                Text(peak, format: .number)
                Spacer()
                Text("stats.chart.hourUTC")
            }
            .font(.caption).foregroundStyle(.secondary)
            .accessibilityHidden(true)
        }
    }

    private var cellHeight: CGFloat {
        #if os(tvOS)
        19
        #else
        15
        #endif
    }
}
