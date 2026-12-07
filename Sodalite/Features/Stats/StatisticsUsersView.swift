import SwiftUI

private enum StatisticsUserSort: String, CaseIterable, Identifiable {
    case sessions, hours, importedHours, estimatedTraffic, tracearrTraffic, measuredTraffic, direct, transcode, lastActivity
    var id: String { rawValue }
    func title(legacy: Bool) -> String {
        switch self {
        case .sessions: String(localized: "stats.history.sessions", defaultValue: "Recorded sessions")
        case .hours: legacy ? String(localized: "stats.history.sourceHours", defaultValue: "Hours reported by source")
            : String(localized: "stats.observed.activeTime", defaultValue: "Observed active time")
        case .importedHours: String(localized: "stats.dashboard.importedDuration", defaultValue: "Reported time from imports")
        case .measuredTraffic: String(localized: "stats.traffic.measuredBytes", defaultValue: "Measured bytes")
        case .estimatedTraffic: String(localized: "stats.traffic.estimatedBytes", defaultValue: "Jellyfin estimate")
        case .tracearrTraffic: String(localized: "stats.traffic.tracearrEstimatedBytes", defaultValue: "Tracearr estimate")
        case .direct: "Direct Play"
        case .transcode: "Transcode"
        case .lastActivity: String(localized: "stats.users.lastActivity", defaultValue: "Last recorded activity")
        }
    }
}

struct StatisticsUsersView: View {
    let model: StatisticsViewModel
    @State private var search = ""
    @State private var sort: StatisticsUserSort = .hours
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        if let dashboard = model.usersDashboard {
            dashboardContent(dashboard.data)
        } else if let report = model.report {
            VStack(alignment: .leading, spacing: 24) {
                StatisticsReportSummary(report: report)
                StatisticsPanel(title: String(localized: "stats.server.users", defaultValue: "Users"), symbol: "person.2") {
                    filters(legacy: true)
                    userRows
                    StatisticsNotice(text: String(localized: "stats.users.note", defaultValue:
                        "Hours sum the source's session durations, including overlaps. Users without a retained session in this period have no recorded activity. Traffic is not recorded by this source. Unknown methods remain in the share denominator."))
                }
                StatisticsCoverageView(report: report)
            }
        }
    }

    private func filters(legacy: Bool) -> some View {
        let legacySorts: [StatisticsUserSort] = [.sessions, .hours, .direct, .transcode, .lastActivity]
        return VStack(alignment: .leading, spacing: 10) {
            TextField("stats.users.search", text: $search)
            Picker("stats.sort.titleLabel", selection: $sort) {
                ForEach(legacy ? legacySorts : StatisticsUserSort.allCases) { Text($0.title(legacy: legacy)).tag($0) }
            }
        }
    }

    private func dashboardContent(_ dashboard: StatisticsDashboardUsers) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            StatisticsDashboardSessionMetrics(totals: dashboard.sessionTotals)
            StatisticsPanel(title: String(localized: "stats.server.users", defaultValue: "Users"), symbol: "person.2") {
                filters(legacy: false)
                let rows = dashboardUsers(dashboard)
                if rows.isEmpty {
                    StatisticsNotice(text: String(localized: "stats.dashboard.noUsers", defaultValue: "No matching users."))
                } else {
                    dashboardRows(rows)
                }
                if dashboard.nextUser != nil {
                    StatisticsNotice(text: String(localized: "stats.dashboard.loadedUsers", defaultValue:
                        "Search and sorting apply to loaded users."))
                    Button("stats.dashboard.moreUsers") { Task { await model.loadMoreDashboardUsers() } }
                        .foregroundStyle(.primary).disabled(model.isLoading)
                }
                StatisticsNotice(text: String(localized: "stats.dashboard.usersNote", defaultValue:
                    "Observed time counts overlapping streams on a user's devices once. Imported time is reported by the original source. Playback method shares use sessions recorded by Mediaflow."))
            }
        }
    }

    private func dashboardUsers(_ dashboard: StatisticsDashboardUsers) -> [StatisticsDashboardUser] {
        var users = dashboard.rows
        if dashboard.nextUser == nil {
            let known = Set(users.map { $0.userId.replacingOccurrences(of: "-", with: "").lowercased() })
            for user in model.users where !known.contains(user.id.replacingOccurrences(of: "-", with: "").lowercased()) {
                users.append(.init(userId: user.id, name: user.name, lastActivityUtcMs: nil, observedSessions: 0,
                    importedSessions: 0, importedWithDuration: 0, importedDurationMs: nil, activeProfileMs: 0,
                    observedDirectPlay: 0, observedTranscode: 0, measuredBytes: nil, estimatedBytes: nil, tracearrEstimatedBytes: nil))
            }
        }
        return users.filter { search.isEmpty || name($0).localizedStandardContains(search) }.sorted {
            let a = sortValue($0), b = sortValue($1)
            return a == b ? $0.id < $1.id : a > b
        }
    }

    private func name(_ row: StatisticsDashboardUser) -> String { row.name ?? model.userName(row.userId) }

    private func sortValue(_ row: StatisticsDashboardUser) -> Double {
        switch sort {
        case .sessions: Double(row.observedSessions + row.importedSessions)
        case .hours: Double(row.activeProfileMs)
        case .importedHours: Double(row.importedDurationMs ?? -1)
        case .measuredTraffic: Double(row.measuredBytes ?? -1)
        case .estimatedTraffic: Double(row.estimatedBytes ?? -1)
        case .tracearrTraffic: Double(row.tracearrEstimatedBytes ?? -1)
        case .direct: row.directRate ?? -1
        case .transcode: row.transcodeRate ?? -1
        case .lastActivity: Double(row.lastActivityUtcMs ?? 0)
        }
    }

    @ViewBuilder private func dashboardRows(_ rows: [StatisticsDashboardUser]) -> some View {
        #if !os(tvOS)
        if sizeClass != .compact {
            Table(rows) {
                TableColumn("stats.history.user") { Text(name($0)) }
                TableColumn("stats.observed.source") { Text($0.observedSessions.formatted()).monospacedDigit() }.width(min: 60, ideal: 90)
                TableColumn("stats.dashboard.importedSessions") { Text($0.importedSessions.formatted()).monospacedDigit() }.width(min: 60, ideal: 90)
                TableColumn("stats.observed.activeTime") { Text(StatisticsFormatting.duration($0.activeProfileMs / 1000)).monospacedDigit() }
                TableColumn("stats.dashboard.importedDuration") { Text(StatisticsFormatting.duration($0.importedDurationMs.map { $0 / 1000 })).monospacedDigit() }
                TableColumn("stats.traffic.measuredBytes") { Text(StatisticsFormatting.bytes($0.measuredBytes)).monospacedDigit() }
                TableColumn("stats.traffic.estimates") { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "Jellyfin · \(StatisticsFormatting.bytes(row.estimatedBytes))")
                        if let estimate = row.tracearrEstimatedBytes {
                            Text(verbatim: "Tracearr · \(StatisticsFormatting.bytes(estimate))").foregroundStyle(.secondary)
                        }
                    }
                    .monospacedDigit()
                }
                TableColumn("Direct Play") { Text(StatisticsFormatting.percent($0.directRate)) }
                TableColumn("Transcode") { Text(StatisticsFormatting.percent($0.transcodeRate)) }
                TableColumn("stats.users.lastActivity") { Text(StatisticsFormatting.dateTime(milliseconds: $0.lastActivityUtcMs)) }
            }
            .frame(height: min(660, CGFloat(rows.count) * 55 + 46))
        } else {
            dashboardCards(rows)
        }
        #else
        dashboardCards(rows)
        #endif
    }

    private func dashboardCards(_ rows: [StatisticsDashboardUser]) -> some View {
        LazyVStack(spacing: 18) {
            ForEach(rows) { user in
                VStack(alignment: .leading, spacing: 10) {
                    Text(name(user)).font(.headline)
                    LabeledContent("stats.observed.sessionCount", value: user.observedSessions.formatted())
                    LabeledContent("stats.dashboard.importedSessions", value: user.importedSessions.formatted())
                    LabeledContent("stats.observed.activeTime", value: StatisticsFormatting.duration(user.activeProfileMs / 1000))
                    LabeledContent("stats.dashboard.importedDuration", value: StatisticsFormatting.duration(user.importedDurationMs.map { $0 / 1000 }))
                    LabeledContent("Direct Play", value: StatisticsFormatting.percent(user.directRate))
                    LabeledContent("Transcode", value: StatisticsFormatting.percent(user.transcodeRate))
                    LabeledContent("stats.traffic.measuredBytes", value: StatisticsFormatting.bytes(user.measuredBytes))
                    LabeledContent("stats.traffic.estimatedBytes", value: StatisticsFormatting.bytes(user.estimatedBytes))
                    if let estimate = user.tracearrEstimatedBytes {
                        LabeledContent("stats.traffic.tracearrEstimatedBytes", value: StatisticsFormatting.bytes(estimate))
                    }
                    LabeledContent("stats.users.lastActivity", value: StatisticsFormatting.dateTime(milliseconds: user.lastActivityUtcMs))
                }
                .font(.subheadline)
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(0.04), in: .rect(cornerRadius: 16))
                .accessibilityElement(children: .combine)
                #if os(tvOS)
                .focusable()
                #endif
            }
        }
    }

    private var sortedUsers: [StatisticsBreakdown] {
        guard let report = model.report else { return [] }
        var rows = report.rows("user")
        for user in model.users where !rows.contains(where: { JellyfinStatisticsService.sameID($0.key, user.id) }) {
            rows.append(.init(kind: "user", key: user.id, label: user.id, sessions: 0, seconds: 0, direct: 0,
                              transcoded: 0, lastActivity: "—", viewers: 0))
        }
        return rows.filter { search.isEmpty || model.userName($0.key).localizedStandardContains(search) }.sorted { a, b in
            let aValue: Double, bValue: Double
            switch sort {
            case .sessions: aValue = Double(a.sessions); bValue = Double(b.sessions)
            case .hours, .importedHours, .estimatedTraffic, .tracearrTraffic, .measuredTraffic:
                aValue = Double(a.seconds); bValue = Double(b.seconds)
            case .direct: aValue = a.directRate ?? -1; bValue = b.directRate ?? -1
            case .transcode:
                aValue = a.sessions > 0 ? Double(a.transcoded) / Double(a.sessions) : -1
                bValue = b.sessions > 0 ? Double(b.transcoded) / Double(b.sessions) : -1
            case .lastActivity:
                return a.lastActivity == b.lastActivity ? a.key < b.key : a.lastActivity > b.lastActivity
            }
            return aValue == bValue ? a.key < b.key : aValue > bValue
        }
    }

    @ViewBuilder private var userRows: some View {
        #if os(tvOS)
        cards
        #else
        if sizeClass == .compact {
            cards
        } else {
            Table(sortedUsers) {
                TableColumn("stats.history.user") { Text(model.userName($0.key)) }
                TableColumn("stats.history.sessions") { Text($0.sessions, format: .number).monospacedDigit() }.width(min: 60, ideal: 90)
                TableColumn("stats.users.hours") { Text(StatisticsFormatting.hours($0.seconds)).monospacedDigit() }.width(min: 55, ideal: 75)
                TableColumn("stats.server.traffic") { _ in Text("—") }.width(min: 55, ideal: 65)
                TableColumn("Direct Play") { Text(StatisticsFormatting.percent($0.directRate)) }.width(min: 70, ideal: 85)
                TableColumn("Transcode") { row in
                    Text(StatisticsFormatting.percent(row.sessions > 0 ? Double(row.transcoded) / Double(row.sessions) : nil))
                }.width(min: 70, ideal: 85)
                TableColumn("stats.users.lastActivity") { Text($0.lastActivity).font(.caption).monospacedDigit() }.width(min: 110, ideal: 135)
            }
            .frame(height: min(660, CGFloat(sortedUsers.count) * 55 + 46))
        }
        #endif
    }

    private var cards: some View {
        LazyVStack(spacing: 18) {
            ForEach(sortedUsers) { user in
                VStack(alignment: .leading, spacing: 10) {
                    Text(model.userName(user.key)).font(.headline)
                    LabeledContent("stats.history.sessions", value: String(user.sessions))
                    LabeledContent("stats.users.hours", value: StatisticsFormatting.hours(user.seconds))
                    LabeledContent("Direct Play", value: StatisticsFormatting.percent(user.directRate))
                    LabeledContent("Transcode", value: StatisticsFormatting.percent(user.sessions > 0 ? Double(user.transcoded) / Double(user.sessions) : nil))
                    LabeledContent("stats.server.traffic", value: "—")
                    LabeledContent("stats.users.lastActivity", value: user.lastActivity)
                }
                .font(.subheadline)
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(0.04), in: .rect(cornerRadius: 16))
                .accessibilityElement(children: .combine)
                #if os(tvOS)
                .focusable()
                #endif
            }
        }
    }
}

struct StatisticsDownloadsView: View {
    let model: StatisticsViewModel
    @State private var search = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            StatisticsPanel(title: String(localized: "stats.downloads.events", defaultValue: "Download requests"), symbol: "arrow.down.circle") {
                StatisticsNotice(text: String(localized: "stats.downloads.source", defaultValue:
                    "Source: Jellyfin activity log, UserDownloadingContent events. Confirms user, item, request time and a client/device description when supplied. This is a request to download, not proof of completion or transferred bytes."))
                TextField("stats.history.search", text: $search)
                let events = model.downloadEvents.filter {
                    search.isEmpty || [$0.name ?? "", $0.shortOverview ?? "", model.userName($0.userID ?? "")]
                        .contains { $0.localizedStandardContains(search) }
                }
                if events.isEmpty, !model.isLoading {
                    StatisticsUnavailable(title: String(localized: "stats.downloads.empty", defaultValue: "No download events in loaded records"),
                        message: String(localized: "stats.downloads.emptyNote", defaultValue: "Other clients may download through streaming or file routes that do not create this event."), symbol: "arrow.down.circle")
                }
                ForEach(events) { event in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(event.name ?? "—").font(.headline)
                        Text(model.userName(event.userID ?? "")).font(.subheadline)
                        if let description = event.shortOverview { Text(description).font(.subheadline).foregroundStyle(.secondary) }
                        Text(event.date.flatMapDateDescription).font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                    .accessibilityElement(children: .combine)
                    #if os(tvOS)
                    .focusable()
                    #endif
                    Divider()
                }
                Text("stats.downloads.scanned \(model.downloadsScanned) \(model.downloadsTotal)")
                    .font(.footnote).foregroundStyle(.secondary)
                if model.downloadsScanned < model.downloadsTotal {
                    Button("stats.history.loadMore") { Task { await model.loadMoreDownloads() } }
                        .foregroundStyle(.primary).disabled(model.isLoading)
                }
            }
            StatisticsNotice(text: String(localized: "stats.downloads.coverage", defaultValue:
                "Only retained log events are available. Older Jellyfin versions may paginate the complete log before filtering downloads. Mediaflow original-file downloads use the logged route; transcode, stream and offline routes in other clients may bypass it. No universal download audit is claimed."))
        }
    }
}

private extension String {
    var flatMapDateDescription: String { ISODateParser.parse(self)?.formatted(date: .abbreviated, time: .standard) ?? self }
}
