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

    private struct Viewer: Identifiable {
        let id: String
        let name: String
        let lastActivity: String
        let sessions: String
        let time: String
        let direct: Double?
        let transcode: Double?
        var measured: Int64?
        var estimated: Int64?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let dashboard = model.usersDashboard?.data {
                StatisticsDashboardSessionMetrics(totals: dashboard.sessionTotals)
                filters(legacy: false)
                rows(dashboardUsers(dashboard).map { user in
                    Viewer(id: user.userId, name: name(user),
                           lastActivity: StatisticsFormatting.dateTime(milliseconds: user.lastActivityUtcMs),
                           sessions: user.sessions.formatted(), time: StatisticsFormatting.duration(user.viewingMs.map { $0 / 1000 }),
                           direct: user.directRate, transcode: user.transcodeRate,
                           measured: user.measuredBytes, estimated: user.combinedEstimate)
                }, legacy: false)
                if dashboard.nextUser != nil {
                    StatisticsNotice(text: String(localized: "stats.dashboard.loadedUsers", defaultValue:
                        "Search and sorting apply to loaded users."))
                    StatisticsLoadMore(isLoading: model.isLoading) { await model.loadMoreDashboardUsers() }
                }
                StatisticsNotice(text: String(localized: "stats.history.combinedDurationNote", defaultValue:
                    "Viewing time uses saved durations and confirmed intervals. Confirmed intervals for the same viewer are counted once. Saved durations can overlap."))
            } else if let report = model.report {
                StatisticsReportSummary(report: report)
                filters(legacy: true)
                rows(sortedUsers.map { user in
                    Viewer(id: user.key, name: model.userName(user.key), lastActivity: user.lastActivity,
                           sessions: user.sessions.formatted(), time: StatisticsFormatting.hours(user.seconds),
                           direct: user.directRate, transcode: user.sessions > 0 ? Double(user.transcoded) / Double(user.sessions) : nil)
                }, legacy: true)
                StatisticsNotice(text: String(localized: "stats.users.note", defaultValue:
                    "Hours sum the source's session durations, including overlaps. Users without a retained session in this period have no recorded activity. Traffic is not recorded by this source. Unknown methods remain in the share denominator."))
                StatisticsCoverageView(report: report)
            }
        }
    }

    private func filters(legacy: Bool) -> some View {
        let legacySorts: [StatisticsUserSort] = [.sessions, .hours, .direct, .transcode, .lastActivity]
        return HStack(spacing: 10) {
            StatisticsSearchField(title: "stats.users.search", text: $search)
            statisticsGlassMenu(selected: sort != .hours) {
                Picker("stats.sort.titleLabel", selection: $sort) {
                    ForEach(legacy ? legacySorts : StatisticsUserSort.allCases) { Text($0.title(legacy: legacy)).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Label(sort.title(legacy: legacy), systemImage: "arrow.up.arrow.down")
                    .labelStyle(.iconOnly)
            }
            .accessibilityLabel(Text("stats.sort.titleLabel"))
            .accessibilityValue(sort.title(legacy: legacy))
        }
    }

    @ViewBuilder private func rows(_ viewers: [Viewer], legacy: Bool) -> some View {
        if viewers.isEmpty {
            StatisticsNotice(text: String(localized: "stats.dashboard.noUsers", defaultValue: "No matching users."))
        } else {
            StatisticsRows(items: viewers) { user in
                StatisticsSummaryRow {
                    StatisticsUserAvatar(userID: user.id, name: user.name, users: model.users)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(user.name).fontWeight(.semibold)
                        Text(user.lastActivity).font(.caption).foregroundStyle(.secondary)
                            .accessibilityLabel(Text("stats.users.lastActivity"))
                            .accessibilityValue(user.lastActivity)
                    }
                } values: {
                    StatisticsValueRow {
                        StatisticsValue(title: legacy ? "stats.users.hours" : "stats.history.viewingTime", value: user.time)
                        StatisticsValue(title: "Direct Play", value: StatisticsFormatting.percent(user.direct), tint: .mint)
                        if !legacy {
                            StatisticsValue(title: "stats.traffic.combinedEstimate", value: StatisticsFormatting.bytes(user.estimated))
                        }
                    }
                    StatisticsValueRow {
                        StatisticsValue(title: "stats.history.sessions", value: user.sessions)
                        StatisticsValue(title: "Transcode", value: StatisticsFormatting.percent(user.transcode), tint: .amber)
                        if !legacy {
                            StatisticsValue(title: "stats.traffic.measuredBytes", value: StatisticsFormatting.bytes(user.measured), tint: .blue)
                        }
                    }
                }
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
}

struct StatisticsDownloadsView: View {
    let model: StatisticsViewModel
    @State private var expanded = Set<Int>()
    @State private var search = ""
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let groups = StatisticsDownloadGroup.grouped(model.downloadEvents)
        VStack(alignment: .leading, spacing: 16) {
            StatisticsSearchField(title: "search.placeholder", text: $search)
            if !groups.isEmpty {
                StatisticsNotice(text: String(localized: "stats.downloads.historyNote"), symbol: "info.circle")
                StatisticsSessionArtwork(model: model, itemIDs: groups.compactMap(\.latest.itemID)) { items in
                    let visible = groups.filter { group in
                        let item = group.latest.itemID.flatMap { items[statisticsPosterKey($0)] }
                        guard item?.isMusic != true else { return false }
                        return search.isEmpty || [item?.title, item?.subtitle, model.userName(group.latest.userID ?? "")]
                            .compactMap { $0 }.contains { $0.localizedStandardContains(search) }
                            || group.events.contains { event in
                                [event.name, event.shortOverview].compactMap { $0 }.contains { $0.localizedStandardContains(search) }
                            }
                    }
                    if visible.isEmpty {
                        empty
                    } else {
                        StatisticsRows(items: visible) { group in
                            download(group, item: group.latest.itemID.flatMap { items[statisticsPosterKey($0)] })
                        }
                    }
                }
            } else if !model.isLoading {
                empty
            }
            if model.downloadsHaveMore {
                StatisticsLoadMore(isLoading: model.isLoading) { await model.loadMoreDownloads() }
            }
        }
    }

    @ViewBuilder private var empty: some View {
        if search.isEmpty {
            StatisticsUnavailable(title: String(localized: "stats.downloads.empty"),
                message: String(localized: "stats.downloads.emptyNote"), symbol: "arrow.down.circle")
        } else {
            ContentUnavailableView.search(text: search)
        }
    }

    private func download(_ group: StatisticsDownloadGroup, item: StatisticsSessionItem?) -> some View {
        let event = group.latest
        let viewer = model.userName(event.userID ?? "")
        return VStack(alignment: .leading, spacing: 0) {
            StatisticsMediaRow(poster: item?.poster, fallback: "arrow.down.circle") {
                Text(item?.title ?? group.events.compactMap(\.name).first ?? event.name ?? String(localized: "stats.history.unknownTitle"))
                    .font(.subheadline.weight(.semibold))
                if let subtitle = item?.subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
                Text(viewer + " · " + (event.sortDate?.formatted(date: .abbreviated, time: .shortened) ?? event.date))
                    .font(.caption).foregroundStyle(.secondary)
                if let description = group.events.compactMap(\.shortOverview).first, !description.isEmpty {
                    Text(description).font(.caption).foregroundStyle(.secondary)
                }
                FlowLayout(spacing: 10) {
                    Text("stats.downloads.recordedRequests \(group.requests)")
                        .foregroundStyle(StatisticsTint.violet.color(in: scheme))
                    if let bytes = group.deliveredBytes {
                        Label(StatisticsFormatting.bytes(bytes), systemImage: "arrow.down.circle")
                            .foregroundStyle(StatisticsTint.blue.color(in: scheme))
                            .accessibilityLabel(Text("stats.downloads.reportedDelivery"))
                            .accessibilityValue(StatisticsFormatting.bytes(bytes))
                    }
                }
                .font(.caption.weight(.medium).monospacedDigit())
            }
            #if os(tvOS)
            .focusable()
            #endif
            if group.events.count > 1 {
                Button {
                    if !expanded.insert(group.id).inserted { expanded.remove(group.id) }
                } label: {
                    HStack {
                        Text("stats.downloads.details")
                        Spacer()
                        Image(systemName: expanded.contains(group.id) ? "chevron.up" : "chevron.down")
                    }
                    .contentShape(Rectangle())
                }
                .font(.caption.weight(.medium)).foregroundStyle(.primary)
                .padding(.horizontal, 12).padding(.bottom, 10)
                if expanded.contains(group.id) {
                    ForEach(group.events) { record in
                        HStack {
                            Text(record.sortDate?.formatted(date: .omitted, time: .standard) ?? record.date)
                            Spacer()
                            Text("stats.downloads.recordedRequests \(max(1, record.requestCount ?? 1))")
                            if let bytes = record.deliveredBytes { Text(StatisticsFormatting.bytes(bytes)) }
                        }
                        .font(.caption.monospacedDigit()).padding(.horizontal, 12).padding(.bottom, 10)
                    }
                }
            }
        }
    }
}
