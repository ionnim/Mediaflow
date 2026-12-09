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
                .init(title: String(localized: "stats.history.sourceHours", defaultValue: "Hours reported by source"), value: StatisticsFormatting.hours(total.seconds), symbol: "clock", tint: .blue),
                .init(title: String(localized: "stats.history.viewers", defaultValue: "Viewers in recorded sessions"), value: String(total.viewers), symbol: "person.2", tint: .pink),
                .init(title: String(localized: "stats.history.directShare", defaultValue: "Direct Play / all sessions"), value: StatisticsFormatting.percent(total.directRate), symbol: "checkmark.circle", tint: .mint)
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
                        let matches = filtered
                        StatisticsSessionPosters(model: model, itemIDs: matches.map(\.itemID)) { posters in
                            rows(matches, posters: posters)
                        }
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

    @ViewBuilder private func rows(_ rows: [StatisticsHistoryRow], posters: [String: URL]) -> some View {
        #if os(tvOS)
        cards(rows, posters: posters)
        #else
        if sizeClass == .compact {
            cards(rows, posters: posters)
        } else {
            Table(rows) {
                TableColumn("stats.history.content") { row in
                    StatisticsHistoryTableTitle(title: row.title, note: row.itemType, url: posters[posterKey(row.itemID)])
                }.width(min: 154, ideal: 250)
                TableColumn("stats.history.date") { Text($0.serverDate).font(.caption).monospacedDigit().lineLimit(2) }.width(min: 95, ideal: 130)
                TableColumn("stats.history.tableViewer") { Text(model.userName($0.userID)).lineLimit(2) }.width(min: 70, ideal: 100)
                TableColumn("stats.live.client") { row in
                    VStack(alignment: .leading) { Text(row.client); Text(row.device).font(.caption).foregroundStyle(.secondary) }
                }.width(min: 90, ideal: 140)
                TableColumn("stats.history.tableDuration") { Text(StatisticsFormatting.duration($0.duration)).monospacedDigit() }.width(min: 65, ideal: 85)
                TableColumn("stats.history.method") { StatisticsMethodBadge(method: $0.method, showsIcon: false) }.width(min: 100, ideal: 120)
                TableColumn("stats.history.progress") { _ in Text("—").foregroundStyle(.secondary) }.width(min: 55, ideal: 65)
            }
            .frame(height: min(660, CGFloat(rows.count) * 66 + 46))
        }
        #endif
    }

    private func cards(_ rows: [StatisticsHistoryRow], posters: [String: URL]) -> some View {
        LazyVStack(spacing: 12) {
            ForEach(rows) { row in
                StatisticsHistoryCard(title: row.title, url: posters[posterKey(row.itemID)]) {
                    Text(row.serverDate).monospacedDigit().foregroundStyle(.secondary)
                    Text(model.userName(row.userID))
                    Text(row.client + " · " + row.device).foregroundStyle(.secondary)
                    StatisticsMethodBadge(method: row.method)
                    LabeledContent("stats.history.duration", value: StatisticsFormatting.duration(row.duration))
                    LabeledContent("stats.history.progress", value: "—")
                }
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
                    if model.displayedObservedHistory != nil {
                        results
                    }
                } else if model.observedAvailable == false, model.failure == nil {
                    StatisticsNotice(text: String(localized: "stats.observed.missing", defaultValue:
                        "Personal session history is available on servers with the Mediaflow Statistics plugin."))
                }
                if personal, let failure = model.failure {
                    StatisticsNotice(text: failure.message, symbol: "exclamationmark.triangle")
                    if failure != .futurePeriod {
                        Button("stats.error.retry") { Task { await model.loadSelection() } }.foregroundStyle(.primary)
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
        let legacy = model.displayedArchive == nil ? [] : model.sessionHistoryRows.filter { $0.id.hasPrefix("imported:") }
        let additionalTime = legacy.compactMap(\.duration).reduce(nil as Int64?, StatisticsFormatting.combine)
        let duration = StatisticsFormatting.combine((page.nativeSessions ?? page.totalSessions) > 0 ? page.activeSeconds : nil,
                                                     page.historicalSeconds ?? additionalTime)
        return VStack(alignment: .leading, spacing: 10) {
            StatisticsMetricGrid(metrics: [
                .init(title: String(localized: "stats.history.sessions", defaultValue: "Recorded sessions"),
                      value: (page.totalSessions + legacy.count).formatted(), symbol: "play.rectangle"),
                .init(title: String(localized: "stats.history.viewingTime", defaultValue: "Viewing time"),
                      value: StatisticsFormatting.duration(duration), symbol: "clock", tint: .blue)
            ])
            if model.displayedArchive?.canLoadMore == true {
                StatisticsNotice(text: String(localized: "stats.history.progressiveTotals", defaultValue:
                    "On this server, the totals are updated as more history is loaded."))
            }
        }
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

    @ViewBuilder private var results: some View {
        let sessions = model.sessionHistoryRows
        if sessions.isEmpty {
            StatisticsUnavailable(title: String(localized: "stats.history.empty", defaultValue: "No matching sessions"),
                message: String(localized: "stats.observed.emptyNote", defaultValue: "Try another period or filter and check when collection began."))
        } else {
            Text("stats.history.shown \(sessions.count)").font(.footnote).foregroundStyle(.secondary)
            let existingPosters = model.displayedArchive?.posters ?? [:]
            StatisticsSessionPosters(model: model, itemIDs: sessions.map(\.itemID).filter { existingPosters[posterKey($0)] == nil }) { posters in
                rows(sessions, posters: posters.merging(model.displayedArchive?.posters ?? [:]) { recorded, _ in recorded })
            }
        }
        if model.sessionHistoryHasMore {
            Button(model.nextHistoryPageIsEarlier ? LocalizedStringKey("stats.history.loadEarlier") : "stats.history.loadMore") {
                Task { await model.loadMoreSessionHistory() }
            }
                .foregroundStyle(.primary).disabled(model.isLoading)
                .accessibilityIdentifier("statistics.history.loadMore")
        }
        if model.archiveLoadFailed {
            StatisticsNotice(text: String(localized: "stats.history.moreFailed", defaultValue:
                "Some sessions could not be loaded."), symbol: "exclamationmark.triangle")
            if model.displayedArchive == nil {
                Button("stats.error.retry") { Task { await model.loadSelection() } }
                    .foregroundStyle(.primary).disabled(model.isLoading)
            }
        }
        StatisticsNotice(text: String(localized: "stats.history.combinedDurationNote", defaultValue:
            "Viewing time uses saved durations and confirmed intervals. Confirmed intervals for the same viewer are counted once. Saved durations can overlap."))
    }

    @ViewBuilder private func rows(_ rows: [StatisticsSessionHistoryRow], posters: [String: URL]) -> some View {
        #if os(tvOS)
        cards(rows, posters: posters)
        #else
        if sizeClass == .compact || personal {
            cards(rows, posters: posters)
        } else {
            Table(rows) {
                TableColumn("stats.history.content") { row in
                    StatisticsHistoryTableTitle(title: title(for: row), note: row.isIncomplete
                        ? String(localized: "stats.observed.incomplete", defaultValue: "Incomplete session") : nil,
                        url: posters[posterKey(row.itemID)])
                }.width(min: 154, ideal: 250)
                TableColumn("stats.history.date") { row in
                    VStack(alignment: .leading, spacing: 2) {
                        if let started = row.started {
                            Text(started.formatted(date: .abbreviated, time: .omitted))
                            Text(started.formatted(date: .omitted, time: .shortened))
                        } else {
                            Text(row.startedLabel).lineLimit(2)
                        }
                    }
                    .font(.caption).monospacedDigit()
                    .accessibilityElement(children: .combine)
                }.width(min: 95, ideal: 130)
                TableColumn("stats.history.tableViewer") { Text($0.viewer ?? "—").lineLimit(2) }.width(min: 70, ideal: 100)
                TableColumn("stats.live.client") { row in
                    VStack(alignment: .leading) {
                        Text(row.client ?? "—")
                        if let device = row.device { Text(device).font(.caption).foregroundStyle(.secondary) }
                    }
                }.width(min: 90, ideal: 140)
                TableColumn("stats.history.tableDuration") { row in
                    Text(StatisticsFormatting.duration(row.duration)).monospacedDigit()
                }.width(min: 65, ideal: 85)
                TableColumn("stats.history.method") { StatisticsMethodBadge(method: $0.method, showsIcon: false) }.width(min: 100, ideal: 120)
                TableColumn("stats.history.progress") { StatisticSessionProgress(progress: $0.progress) }.width(min: 55, ideal: 70)
            }
            .frame(height: min(660, CGFloat(rows.count) * 66 + 46))
        }
        #endif
    }

    private func title(for row: StatisticsSessionHistoryRow) -> String {
        row.title ?? String(localized: "stats.history.unknownTitle", defaultValue: "Title unavailable")
    }

    private func cards(_ rows: [StatisticsSessionHistoryRow], posters: [String: URL]) -> some View {
        LazyVStack(spacing: 12) {
            ForEach(rows) { row in
                StatisticsHistoryCard(title: title(for: row), url: posters[posterKey(row.itemID)]) {
                    Text(row.startedLabel).monospacedDigit().foregroundStyle(.secondary)
                    if !personal, let name = row.viewer { Text(name) }
                    if let endedAt = row.endedAt {
                        LabeledContent("stats.observed.endedAt", value: StatisticsFormatting.dateTime(endedAt))
                    }
                    let client = [row.client, row.device].compactMap { $0 }.joined(separator: " · ")
                    if !client.isEmpty {
                        Text(client).foregroundStyle(.secondary)
                    }
                    StatisticsMethodBadge(method: row.method)
                    if !row.detailValues.isEmpty {
                        Text(row.detailValues.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                    }
                    LabeledContent("stats.history.tableDuration") {
                        Text(StatisticsFormatting.duration(row.duration)).monospacedDigit()
                    }
                    LabeledContent("stats.history.progress") { StatisticSessionProgress(progress: row.progress) }
                    if row.isIncomplete { Text("stats.observed.incomplete").font(.caption).foregroundStyle(.secondary) }
                }
                .accessibilityIdentifier("statistics.history.session.\(row.id)")
            }
        }
    }
}

private func posterKey(_ id: String) -> String {
    JellyfinStatisticsService.posterItemKey(id) ?? ""
}

private struct StatisticsHistoryTableTitle: View {
    let title: String
    let note: String?
    let url: URL?

    var body: some View {
        HStack(spacing: 10) {
            StatisticsPoster(url: url, width: 35)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.medium)).lineLimit(2)
                if let note, !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

private struct StatisticsHistoryCard<Details: View>: View {
    let title: String
    let url: URL?
    @ViewBuilder let details: () -> Details

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            StatisticsPoster(url: url, width: posterWidth)
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
                details()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.subheadline)
        .padding(14)
        .background(.primary.opacity(0.05), in: .rect(cornerRadius: 16))
        .accessibilityElement(children: .combine)
        #if os(tvOS)
        .focusable()
        #endif
    }

    private var posterWidth: CGFloat {
        #if os(tvOS)
        96
        #else
        68
        #endif
    }
}

private struct StatisticSessionProgress: View {
    let progress: Double?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .trailing, spacing: 5) {
            Text(StatisticsFormatting.percent(progress)).monospacedDigit()
            if let progress {
                StatisticsMeter(fraction: progress, color: StatisticsTint.blue.color(in: colorScheme))
                    .frame(width: 44)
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
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let report {
            VStack(alignment: .leading, spacing: 24) {
                StatisticsReportSummary(report: report)
                StatisticsPanel(title: String(localized: "stats.activity.days", defaultValue: "Sessions by start date")) {
                    StatisticsCountChart(values: report.rows("day").sorted { $0.key < $1.key }
                        .map { .init(name: $0.key, count: $0.sessions) }, dates: .day)
                }
                LazyVGrid(columns: [.init(.adaptive(minimum: chartWidth), alignment: .top)], spacing: 24) {
                    StatisticsPanel(title: String(localized: "stats.activity.weekdays", defaultValue: "Starts by weekday"),
                                    symbol: "calendar", tint: .blue) {
                        StatisticsCountChart(values: weekdayCounts(report), tint: .blue)
                    }
                    StatisticsPanel(title: String(localized: "stats.activity.hours", defaultValue: "Starts by hour"),
                                    symbol: "clock", tint: .mint) {
                        StatisticsCountChart(values: (0..<24).map { hour in
                            GenreCount(name: String(format: "%02d", hour), count: report.rows("hour").first { Int($0.key) == hour }?.sessions ?? 0)
                        }, tint: .mint)
                    }
                    StatisticsPanel(title: String(localized: "stats.activity.clients", defaultValue: "Clients and Direct Play"), symbol: "desktopcomputer") {
                        ForEach(report.rows("client").sorted { $0.sessions > $1.sessions }) { row in
                            VStack(alignment: .leading, spacing: 7) {
                                HStack { Text(row.label); Spacer(); Text(StatisticsFormatting.percent(row.directRate)).monospacedDigit() }
                                if let direct = row.directRate {
                                    StatisticsMeter(fraction: direct, color: StatisticsTint.mint.color(in: colorScheme))
                                }
                                Text("stats.activity.clientSessions \(row.sessions) \(row.transcoded)")
                                    .font(.caption).foregroundStyle(.secondary)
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
    private func weekdayCounts(_ report: StatisticsPlaybackReport) -> [GenreCount] {
        let names = Calendar.current.shortStandaloneWeekdaySymbols
        return [1, 2, 3, 4, 5, 6, 0].map { day in
            GenreCount(name: names[day], count: report.rows("weekday").first { Int($0.key) == day }?.sessions ?? 0)
        }
    }
}

struct StatisticsDashboardActivityView: View {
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
                LazyVGrid(columns: [.init(.adaptive(minimum: 310), alignment: .top)], spacing: 24) {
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
                        }, tint: .blue)
                    }
                }
            }
            if !activity.clients.isEmpty || !activity.methods.isEmpty {
                LazyVGrid(columns: [.init(.adaptive(minimum: 310), alignment: .top)], spacing: 24) {
                    if !activity.clients.isEmpty {
                        StatisticsPanel(title: String(localized: "stats.dashboard.clients", defaultValue: "Sessions by client"),
                                        symbol: "desktopcomputer", tint: .blue) {
                            let counts = activity.clients.map { GenreCount(name: $0.key ?? unavailable, count: $0.sessions) }
                            StatisticsDistribution(values: counts, limit: 30, tint: .blue)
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
            if !activity.titles.isEmpty {
                StatisticsPanel(title: String(localized: "stats.activity.content", defaultValue: "Content by recorded sessions"), symbol: "film.stack") {
                    ForEach(activity.titles) { title in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(title.name ?? unavailable).font(.headline)
                            Text("stats.dashboard.titleTotals \(title.observed + title.imported) \(title.viewers)")
                                .font(.subheadline).foregroundStyle(.secondary)
                            if let ms = title.viewingMs {
                                LabeledContent("stats.history.viewingTime", value: StatisticsFormatting.duration(ms / 1000))
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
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
