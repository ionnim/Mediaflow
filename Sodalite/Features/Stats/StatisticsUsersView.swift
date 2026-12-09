import SwiftUI

private enum StatisticsUserSort: String, CaseIterable, Identifiable {
    case sessions, hours, estimatedTraffic, measuredTraffic, direct, transcode, lastActivity
    var id: String { rawValue }
    func title(legacy: Bool) -> String {
        switch self {
        case .sessions: String(localized: "stats.history.sessions", defaultValue: "Recorded sessions")
        case .hours: legacy ? String(localized: "stats.history.sourceHours", defaultValue: "Hours reported by source")
            : String(localized: "stats.history.viewingTime", defaultValue: "Viewing time")
        case .measuredTraffic: String(localized: "stats.traffic.measuredBytes", defaultValue: "Measured bytes")
        case .estimatedTraffic: String(localized: "stats.traffic.combinedEstimate", defaultValue: "Estimated traffic")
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
                StatisticsNotice(text: String(localized: "stats.history.combinedDurationNote", defaultValue:
                    "Viewing time uses saved durations and confirmed intervals. Confirmed intervals for the same viewer are counted once. Saved durations can overlap."))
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
        case .sessions: Double(row.sessions)
        case .hours: Double(row.viewingMs ?? -1)
        case .measuredTraffic: Double(row.measuredBytes ?? -1)
        case .estimatedTraffic: Double(row.combinedEstimate ?? -1)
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
                TableColumn("stats.history.sessions") { Text($0.sessions.formatted()).monospacedDigit() }.width(min: 60, ideal: 90)
                TableColumn("stats.history.viewingTime") { Text(StatisticsFormatting.duration($0.viewingMs.map { $0 / 1000 })).monospacedDigit() }
                TableColumn("stats.traffic.measuredBytes") { Text(StatisticsFormatting.bytes($0.measuredBytes)).monospacedDigit() }
                TableColumn("stats.traffic.combinedEstimate") { Text(StatisticsFormatting.bytes($0.combinedEstimate)).monospacedDigit() }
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
                    LabeledContent("stats.history.sessions", value: user.sessions.formatted())
                    LabeledContent("stats.history.viewingTime", value: StatisticsFormatting.duration(user.viewingMs.map { $0 / 1000 }))
                    LabeledContent("Direct Play", value: StatisticsFormatting.percent(user.directRate))
                    LabeledContent("Transcode", value: StatisticsFormatting.percent(user.transcodeRate))
                    LabeledContent("stats.traffic.measuredBytes", value: StatisticsFormatting.bytes(user.measuredBytes))
                    LabeledContent("stats.traffic.combinedEstimate", value: StatisticsFormatting.bytes(user.combinedEstimate))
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
            case .hours, .estimatedTraffic, .measuredTraffic:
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
                        if let count = event.requestCount {
                            Text("stats.downloads.recordedRequests \(count)").font(.caption).foregroundStyle(.secondary)
                        }
                        if let bytes = event.deliveredBytes {
                            LabeledContent("stats.downloads.reportedDelivery", value: StatisticsFormatting.bytes(bytes))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                    .accessibilityElement(children: .combine)
                    #if os(tvOS)
                    .focusable()
                    #endif
                    Divider()
                }
                if model.downloadsHaveMore {
                    Button("stats.history.loadMore") { Task { await model.loadMoreDownloads() } }
                        .foregroundStyle(.primary).disabled(model.isLoading)
                }
            }
            StatisticsNotice(text: String(localized: "stats.downloads.historyNote", defaultValue:
                "Coverage depends on which download requests the clients and server saved. A request can appear without a recorded transfer size or confirmation of completion."))
        }
    }
}

private extension String {
    var flatMapDateDescription: String { ISODateParser.parse(self)?.formatted(date: .abbreviated, time: .standard) ?? self }
}
