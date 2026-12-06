import SwiftUI

private enum StatisticsUserSort: String, CaseIterable, Identifiable {
    case sessions, hours, direct, transcode, lastActivity
    var id: String { rawValue }
    var title: String {
        switch self {
        case .sessions: String(localized: "stats.history.sessions", defaultValue: "Recorded sessions")
        case .hours: String(localized: "stats.history.sourceHours", defaultValue: "Hours reported by source")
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
        if let report = model.report {
            VStack(alignment: .leading, spacing: 24) {
                StatisticsReportSummary(report: report)
                StatisticsPanel(title: String(localized: "stats.server.users", defaultValue: "Users"), symbol: "person.2") {
                    TextField("stats.users.search", text: $search)
                    Picker("stats.sort.titleLabel", selection: $sort) {
                        ForEach(StatisticsUserSort.allCases) { Text($0.title).tag($0) }
                    }
                    userRows
                    StatisticsNotice(text: String(localized: "stats.users.note", defaultValue:
                        "Hours sum the source's session durations, including overlaps. Users without a retained session in this period have no recorded activity. Traffic is not recorded by this source. Unknown methods remain in the share denominator."))
                }
                StatisticsCoverageView(report: report)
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
            case .hours: aValue = Double(a.seconds); bValue = Double(b.seconds)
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
