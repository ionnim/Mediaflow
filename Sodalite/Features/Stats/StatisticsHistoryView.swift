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
                .init(title: String(localized: "stats.history.sessions", defaultValue: "Recorded sessions"), value: String(total.sessions), symbol: "play.rectangle"),
                .init(title: String(localized: "stats.history.sourceHours", defaultValue: "Hours reported by source"), value: StatisticsFormatting.hours(total.seconds), symbol: "clock"),
                .init(title: String(localized: "stats.history.viewers", defaultValue: "Viewers in recorded sessions"), value: String(total.viewers), symbol: "person.2"),
                .init(title: String(localized: "stats.history.directShare", defaultValue: "Direct Play / all sessions"), value: StatisticsFormatting.percent(total.directRate), symbol: "checkmark.circle")
            ])
        }
    }
}

struct StatisticsHistoryView: View {
    let model: StatisticsViewModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var search = ""
    @State private var userID = ""
    @State private var client = ""
    @State private var method = ""
    @State private var sort: StatisticsHistorySort = .newest

    var body: some View {
        if let report = model.report {
            VStack(alignment: .leading, spacing: 24) {
                StatisticsReportSummary(report: report)
                StatisticsPanel(title: String(localized: "stats.server.history", defaultValue: "History"), symbol: "clock.arrow.circlepath") {
                    TextField("stats.history.search", text: $search)
                        .accessibilityIdentifier("statistics.history.search")
                    filters
                    StatisticsNotice(text: String(localized: "stats.history.loadedFilters", defaultValue:
                        "Search, filters and sorting apply to loaded records. Load more to include older sessions. Full-period summaries above include every retained record in the period."))
                    Text("stats.history.loaded \(model.historyRows.count) \(report.total?.sessions ?? 0)")
                        .font(.footnote).foregroundStyle(.secondary)
                    if filtered.isEmpty {
                        StatisticsUnavailable(title: String(localized: "stats.history.empty", defaultValue: "No matching sessions"),
                            message: String(localized: "stats.history.emptyNote", defaultValue: "Try another period or filter, or load older records."))
                    } else {
                        rows
                    }
                    StatisticsNotice(text: String(localized: "stats.history.durationNote", defaultValue:
                        "A row is one source session, not a completed view. Duration is Playback Reporting's active-time calculation. Position, watched percentage and completion are not recorded; they are not inferred from duration. Concurrent sessions are summed."))
                    if model.historyHasMore {
                        Button("stats.history.loadMore") { Task { await model.loadMoreHistory() } }
                            .foregroundStyle(.primary).disabled(model.isLoading)
                    }
                }
                StatisticsCoverageView(report: report)
            }
        }
    }

    private var filters: some View {
        ViewThatFits(in: .horizontal) {
            HStack { filterControls }
            VStack(alignment: .leading) { filterControls }
        }
    }

    @ViewBuilder private var filterControls: some View {
        Picker("stats.history.user", selection: $userID) {
            Text("stats.filter.allUsers").tag("")
            ForEach(model.users) { user in Text(user.name).tag(user.id) }
        }
        Picker("stats.live.client", selection: $client) {
            Text("stats.filter.allClients").tag("")
            ForEach(Array(Set(model.historyRows.map(\.client))).sorted(), id: \.self) { Text($0).tag($0) }
        }
        Picker("stats.history.method", selection: $method) {
            Text("stats.filter.allMethods").tag("")
            ForEach(StatisticsPlaybackMethod.allCases) { Text($0.title).tag($0.rawValue) }
        }
        Picker("stats.sort.titleLabel", selection: $sort) {
            ForEach(StatisticsHistorySort.allCases) { Text($0.title).tag($0) }
        }
    }

    private var filtered: [StatisticsHistoryRow] {
        model.historyRows.filter { row in
            (userID.isEmpty || JellyfinStatisticsService.sameID(row.userID, userID))
                && (client.isEmpty || row.client == client) && (method.isEmpty || row.method.rawValue == method)
                && (search.isEmpty || [row.title, row.client, row.device, model.userName(row.userID)]
                    .contains { $0.localizedStandardContains(search) })
        }.sorted { a, b in
            switch sort {
            case .newest: (a.serverDate, a.id) > (b.serverDate, b.id)
            case .oldest: (a.serverDate, a.id) < (b.serverDate, b.id)
            case .duration: a.duration == b.duration ? a.id > b.id : (a.duration ?? -1) > (b.duration ?? -1)
            case .title: a.title == b.title ? a.id > b.id : a.title.localizedStandardCompare(b.title) == .orderedAscending
            }
        }
    }

    @ViewBuilder private var rows: some View {
        #if os(tvOS)
        cards
        #else
        if sizeClass == .compact {
            cards
        } else {
            Table(filtered) {
                TableColumn("stats.history.date") { Text($0.serverDate).font(.caption).monospacedDigit() }.width(min: 95, ideal: 130)
                TableColumn("stats.history.content") { row in
                    VStack(alignment: .leading) { Text(row.title); Text(row.itemType).font(.caption).foregroundStyle(.secondary) }
                }.width(min: 130, ideal: 230)
                TableColumn("stats.history.user") { Text(model.userName($0.userID)) }.width(min: 70, ideal: 100)
                TableColumn("stats.live.client") { row in
                    VStack(alignment: .leading) { Text(row.client); Text(row.device).font(.caption).foregroundStyle(.secondary) }
                }.width(min: 90, ideal: 140)
                TableColumn("stats.history.duration") { Text(StatisticsFormatting.duration($0.duration)).monospacedDigit() }.width(min: 65, ideal: 85)
                TableColumn("stats.history.method") { Text($0.method.title).font(.caption) }.width(min: 85, ideal: 110)
                TableColumn("stats.history.progress") { _ in Text("—").foregroundStyle(.secondary) }.width(min: 55, ideal: 65)
            }
            .frame(height: min(660, CGFloat(filtered.count) * 62 + 46))
        }
        #endif
    }

    private var cards: some View {
        LazyVStack(spacing: 18) {
            ForEach(filtered) { row in
                VStack(alignment: .leading, spacing: 10) {
                    Text(row.title).font(.headline)
                    HStack { Text(model.userName(row.userID)); Spacer(); Text(row.serverDate).monospacedDigit() }
                    Text(row.client + " · " + row.device).foregroundStyle(.secondary)
                    HStack { Text(row.method.title); Spacer(); Text(StatisticsFormatting.duration(row.duration)).monospacedDigit() }
                    LabeledContent("stats.history.progress", value: "—")
                }
                .font(.subheadline)
                .padding(18)
                .background(.primary.opacity(0.04), in: .rect(cornerRadius: 16))
                .accessibilityElement(children: .combine)
                #if os(tvOS)
                .focusable()
                #endif
            }
        }
    }
}

struct StatisticsObservedHistoryView: View {
    @Bindable var model: StatisticsViewModel
    let personal: Bool
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var draftSearch = ""
    @State private var draftClient = ""

    private var filters: Binding<StatisticsObservedHistoryFilters> {
        personal ? $model.personalFilters : $model.historyFilters
    }

    private var title: String {
        personal
            ? String(localized: "stats.observed.personalTitle", defaultValue: "Your session history")
            : String(localized: "stats.server.history", defaultValue: "History")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if let page = model.displayedObservedHistory {
                summary(page)
            }
            StatisticsPanel(title: title, symbol: "clock.arrow.circlepath") {
                if model.observedAvailable == true {
                    if personal { StatisticsPeriodPicker(range: $model.personalRange) }
                    filterControls
                    if let page = model.displayedObservedHistory {
                        results(page)
                    }
                } else if model.observedAvailable == false, model.failure == nil {
                    StatisticsNotice(text: String(localized: "stats.observed.missing", defaultValue:
                        "Personal session history is available on servers with the Mediaflow Statistics plugin."))
                }
                if personal, let failure = model.failure {
                    StatisticsNotice(text: failure.message, symbol: "exclamationmark.triangle")
                    if failure != .futurePeriod {
                        Button("common.retry") { Task { await model.loadSelection() } }.foregroundStyle(.primary)
                    }
                }
                if personal, model.isLoading {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            if let page = model.displayedObservedHistory {
                StatisticsObservedCoverageView(coverage: page.coverage)
            }
        }
        .onAppear {
            draftSearch = filters.wrappedValue.search
            draftClient = filters.wrappedValue.client
        }
    }

    private func summary(_ page: StatisticsObservedHistoryPage) -> some View {
        StatisticsMetricGrid(metrics: [
            .init(title: String(localized: "stats.history.sessions", defaultValue: "Recorded sessions"),
                  value: String(page.totalSessions), symbol: "play.rectangle"),
            .init(title: String(localized: "stats.observed.activeTime", defaultValue: "Observed active time"),
                  value: StatisticsFormatting.duration(page.activeSeconds), symbol: "clock")
        ])
    }

    private var filterControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("stats.history.search", text: $draftSearch)
                .onSubmit(applySearch)
                .accessibilityIdentifier("statistics.history.search")
            TextField("stats.observed.clientFilter", text: $draftClient)
                .onSubmit(applySearch)
            Button("stats.observed.applySearch", action: applySearch)
                .foregroundStyle(.primary)
            ViewThatFits(in: .horizontal) {
                HStack { filterMenus }
                VStack(alignment: .leading) { filterMenus }
            }
        }
    }

    @ViewBuilder private var filterMenus: some View {
        if !personal {
            Picker("stats.history.user", selection: filters.userID) {
                Text("stats.filter.allUsers").tag("")
                ForEach(model.users) { user in Text(user.name).tag(user.id) }
            }
            .pickerStyle(.menu)
        }
        Picker("stats.history.method", selection: filters.method) {
            Text("stats.filter.allMethods").tag("")
            ForEach(StatisticsPlaybackMethod.allCases) { Text($0.title).tag($0.rawValue) }
        }
        .pickerStyle(.menu)
        Picker("stats.sort.titleLabel", selection: filters.sort) {
            ForEach(StatisticsHistorySort.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu)
    }

    private func applySearch() {
        var update = filters.wrappedValue
        update.search = draftSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        update.client = draftClient.trimmingCharacters(in: .whitespacesAndNewlines)
        filters.wrappedValue = update
    }

    @ViewBuilder private func results(_ page: StatisticsObservedHistoryPage) -> some View {
        Text("stats.history.loaded \(page.rows.count) \(page.totalSessions)")
            .font(.footnote).foregroundStyle(.secondary)
        if page.rows.isEmpty {
            StatisticsUnavailable(title: String(localized: "stats.history.empty", defaultValue: "No matching sessions"),
                message: String(localized: "stats.observed.emptyNote", defaultValue: "Try another period or filter and check when collection began."))
        } else {
            rows(page.rows)
        }
        if page.nextCursor != nil {
            Button("stats.history.loadMore") { Task { await model.loadMoreObservedHistory() } }
                .foregroundStyle(.primary).disabled(model.isLoading)
        }
        StatisticsNotice(text: String(localized: "stats.observed.durationNote", defaultValue:
            "Totals apply to the selected period and filters. Overlapping intervals for the same viewer count once. Progress shows the last reported position. Incomplete sessions may only contain part of the active time."))
    }

    @ViewBuilder private func rows(_ rows: [StatisticsObservedHistoryRow]) -> some View {
        #if os(tvOS)
        cards(rows)
        #else
        if sizeClass == .compact || personal {
            cards(rows)
        } else {
            Table(rows) {
                TableColumn("stats.history.date") { row in
                    Text(StatisticsFormatting.dateTime(row.startedAt)).font(.caption).monospacedDigit()
                }.width(min: 95, ideal: 130)
                TableColumn("stats.history.content") { row in
                    VStack(alignment: .leading) {
                        Text(row.title)
                        if row.isIncomplete { Text("stats.observed.incomplete").font(.caption).foregroundStyle(.secondary) }
                    }
                }.width(min: 130, ideal: 220)
                TableColumn("stats.history.user") { Text($0.userName ?? "—") }.width(min: 70, ideal: 100)
                TableColumn("stats.live.client") { row in
                    VStack(alignment: .leading) {
                        Text(row.client ?? "—")
                        if let device = row.device { Text(device).font(.caption).foregroundStyle(.secondary) }
                    }
                }.width(min: 90, ideal: 140)
                TableColumn("stats.history.duration") { Text(StatisticsFormatting.duration($0.activeSeconds)).monospacedDigit() }
                    .width(min: 65, ideal: 85)
                TableColumn("stats.history.method") { Text($0.method.title).font(.caption) }.width(min: 85, ideal: 110)
                TableColumn("stats.history.progress") { Text(StatisticsFormatting.percent($0.progress)) }.width(min: 55, ideal: 70)
            }
            .frame(height: min(660, CGFloat(rows.count) * 62 + 46))
        }
        #endif
    }

    private func cards(_ rows: [StatisticsObservedHistoryRow]) -> some View {
        LazyVStack(spacing: 18) {
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 10) {
                    Text(row.title).font(.headline)
                    HStack {
                        if !personal, let name = row.userName { Text(name); Spacer() }
                        Text(StatisticsFormatting.dateTime(row.startedAt)).monospacedDigit()
                    }
                    if let endedAt = row.endedAt {
                        LabeledContent("stats.observed.endedAt", value: StatisticsFormatting.dateTime(endedAt))
                    }
                    let client = [row.client, row.device].compactMap { $0 }.joined(separator: " · ")
                    if !client.isEmpty {
                        Text(client).foregroundStyle(.secondary)
                    }
                    HStack { Text(row.method.title); Spacer(); Text(StatisticsFormatting.duration(row.activeSeconds)).monospacedDigit() }
                    LabeledContent("stats.history.progress", value: StatisticsFormatting.percent(row.progress))
                    if row.isIncomplete { Text("stats.observed.incomplete").font(.caption).foregroundStyle(.secondary) }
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

private struct StatisticsObservedCoverageView: View {
    let coverage: StatisticsObservedCoverage
    @State private var showGaps = false

    var body: some View {
        StatisticsPanel(title: String(localized: "stats.history.coverage", defaultValue: "Available history"), symbol: "calendar.badge.clock") {
            LabeledContent("stats.observed.collectionStarted", value: StatisticsFormatting.dateTime(coverage.collectionStartedAt))
            if let retention = coverage.retentionBoundary {
                LabeledContent("stats.observed.retainedSince", value: StatisticsFormatting.dateTime(retention))
            }
            LabeledContent("stats.history.firstRecord", value: StatisticsFormatting.dateTime(coverage.earliestRecordedAt))
            LabeledContent("stats.history.lastRecord", value: StatisticsFormatting.dateTime(coverage.latestRecordedAt))
            LabeledContent("stats.observed.coverageAsOf", value: StatisticsFormatting.dateTime(coverage.asOf))
            if !coverage.gaps.isEmpty {
                #if os(tvOS)
                Button {
                    showGaps.toggle()
                } label: {
                    Label {
                        Text("stats.observed.gapCount \(coverage.gaps.count)")
                    } icon: {
                        Image(systemName: showGaps ? "chevron.down" : "chevron.right")
                    }
                }
                .buttonStyle(.bordered).tint(.primary)
                if showGaps { gapDates }
                #else
                DisclosureGroup {
                    gapDates
                } label: {
                    Text("stats.observed.gapCount \(coverage.gaps.count)")
                }
                #endif
            }
            if coverage.gapsTruncated == true {
                StatisticsNotice(text: String(localized: "stats.observed.gapsTruncated", defaultValue:
                    "Only the most recent collection gaps are shown."))
            }
            StatisticsNotice(text: String(localized: "stats.observed.coverageNote", defaultValue:
                "Source: Mediaflow Statistics. Only observed intervals are included. Data before collection, during gaps or from clients that did not send reports may be missing. Dates are shown in your time zone."))
        }
    }

    private var gapDates: some View {
        ForEach(coverage.gaps.indices, id: \.self) { index in
            let gap = coverage.gaps[index]
            LabeledContent(StatisticsFormatting.dateTime(gap.start), value: StatisticsFormatting.dateTime(gap.end))
        }
    }
}

struct StatisticsActivityView: View {
    let report: StatisticsPlaybackReport?
    var body: some View {
        if let report {
            VStack(alignment: .leading, spacing: 24) {
                StatisticsReportSummary(report: report)
                StatisticsPanel(title: String(localized: "stats.activity.days", defaultValue: "Sessions by start date")) {
                    StatisticsCountChart(values: report.rows("day").sorted { $0.key < $1.key }.map { .init(name: $0.key, count: $0.sessions) })
                }
                LazyVGrid(columns: [.init(.adaptive(minimum: chartWidth), alignment: .top)], spacing: 24) {
                    StatisticsPanel(title: String(localized: "stats.activity.weekdays", defaultValue: "Starts by weekday")) {
                        StatisticsCountChart(values: weekdayCounts(report))
                    }
                    StatisticsPanel(title: String(localized: "stats.activity.hours", defaultValue: "Starts by hour")) {
                        StatisticsCountChart(values: (0..<24).map { hour in
                            GenreCount(name: String(format: "%02d", hour), count: report.rows("hour").first { Int($0.key) == hour }?.sessions ?? 0)
                        })
                    }
                    StatisticsPanel(title: String(localized: "stats.activity.clients", defaultValue: "Clients and Direct Play"), symbol: "desktopcomputer") {
                        ForEach(report.rows("client").sorted { $0.sessions > $1.sessions }) { row in
                            VStack(alignment: .leading, spacing: 7) {
                                HStack { Text(row.label); Spacer(); Text(StatisticsFormatting.percent(row.directRate)).monospacedDigit() }
                                ProgressView(value: row.directRate ?? 0).tint(.green)
                                Text("stats.activity.clientSessions \(row.sessions) \(row.transcoded)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        StatisticsNotice(text: String(localized: "stats.activity.directDenominator", defaultValue:
                            "Direct Play divided by all recorded sessions for this client, including unknown methods. Direct Stream is shown separately from Direct Play."))
                    }
                    StatisticsPanel(title: String(localized: "stats.activity.methods", defaultValue: "Reported playback methods"), symbol: "arrow.triangle.2.circlepath") {
                        StatisticsDistribution(values: counts(report, "method"), denominator: report.total?.sessions, limit: 30)
                    }
                }
                StatisticsPanel(title: String(localized: "stats.activity.completion", defaultValue: "Views, completions and concurrent streams"), symbol: "checkmark.seal") {
                    StatisticsNotice(text: String(localized: "stats.activity.completionNote", defaultValue:
                        "This source stores sessions and durations, without position intervals or end timestamps. Started/partial/completed views and historical concurrency cannot be reliably calculated. Client–source-codec compatibility also needs continuous telemetry; transcode output codecs alone do not prove compatibility."))
                }
                StatisticsPanel(title: String(localized: "stats.activity.content", defaultValue: "Content by recorded sessions"), symbol: "film.stack") {
                    ForEach(Array(report.rows("content").sorted { $0.sessions == $1.sessions ? $0.seconds > $1.seconds : $0.sessions > $1.sessions }.prefix(20))) { row in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(row.label).font(.headline)
                            Text("stats.activity.contentTotals \(row.sessions) \(StatisticsFormatting.hours(row.seconds)) \(row.viewers)")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Divider()
                    }
                    StatisticsNotice(text: String(localized: "stats.activity.contentNote", defaultValue:
                        "Unique viewers are counted within the selected period. These are source sessions, not validated views. Completion share and series marathons need position and episode history."))
                }
                StatisticsCoverageView(report: report)
            }
        }
    }

    private var chartWidth: CGFloat {
        #if os(tvOS)
        460
        #else
        310
        #endif
    }
    private func counts(_ report: StatisticsPlaybackReport, _ kind: String) -> [GenreCount] {
        report.rows(kind).sorted { $0.sessions > $1.sessions }.map { GenreCount(name: $0.label, count: $0.sessions) }
    }
    private func weekdayCounts(_ report: StatisticsPlaybackReport) -> [GenreCount] {
        let names = Calendar.current.shortStandaloneWeekdaySymbols
        return [1, 2, 3, 4, 5, 6, 0].map { day in
            GenreCount(name: names[day], count: report.rows("weekday").first { Int($0.key) == day }?.sessions ?? 0)
        }
    }
}
