import SwiftUI
import Charts

struct StatisticsLibraryView: View {
    let model: StatisticsViewModel
    @Environment(\.dependencies) private var dependencies
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedItem: JellyfinItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if let snapshot = model.library, snapshot.libraries.isEmpty {
                ContentUnavailableView("stats.library.empty", systemImage: "externaldrive")
            } else if let snapshot = model.library {
                VStack(alignment: .leading, spacing: 24) {
                    StatisticsMetricGrid(metrics: [
                        .init(title: snapshot.complete ? String(localized: "stats.library.logical") : String(localized: "stats.library.scannedTotal"), value: snapshot.logicalItems.formatted(), symbol: "rectangle.stack"),
                        .init(title: String(localized: "stats.library.metadataBytes", defaultValue: "Known file sizes"), value: knownSize(snapshot.knownBytes, partial: !snapshot.complete || snapshot.unknownSizes > 0), symbol: "internaldrive", tint: .blue),
                        .init(title: String(localized: "stats.library.versions", defaultValue: "Unique file versions"), value: String(snapshot.versions), symbol: "square.on.square", tint: .mint),
                        .init(title: String(localized: "stats.library.moviesEpisodes", defaultValue: "Movies / episodes"), value: "\(snapshot.videoTotals?.movies ?? snapshot.movies) / \(snapshot.videoTotals?.episodes ?? snapshot.episodes)", symbol: "film.stack", tint: .pink)
                    ])
                    if !snapshot.complete {
                        StatisticsNotice(text: String(localized: "stats.library.capped", defaultValue:
                            "Partial snapshot: the scan stops at 20,000 items. File sizes, genres and quality cover scanned items only. Library item totals are returned by Jellyfin."), symbol: "exclamationmark.triangle")
                    }
                    if snapshot.unknownSizes > 0 {
                        StatisticsNotice(text: String(localized: "stats.library.unknownSizes", defaultValue:
                            "Items or file versions without a known size: \(snapshot.unknownSizes). The displayed size is a lower bound from metadata, not used or free disk space."))
                    }
                    catalogMix(snapshot)
                    libraryRows(snapshot)
                    StatisticsExplanation(text: String(localized: "stats.library.countRules", defaultValue:
                        "This snapshot covers libraries available to this profile. Catalog items exclude folders and virtual entries. Alternative media sources count as file versions. Identical paths (source ID fallback) are counted once across libraries and assigned to the first library by name. Sizes come from Jellyfin metadata; filesystem links, remote sources and physical disk allocation are not verified."))
                    StatisticsLibraryCoverageView(model: model)
                        .id(snapshot.fetchedAt)
                    if let history = model.libraryHistory {
                        let visible = history.points.filter { point in
                            snapshot.libraries.contains { JellyfinStatisticsService.sameID($0.id, point.libraryId) }
                        }
                        if !visible.isEmpty { StatisticsSnapshotChart(points: visible) }
                    }
                    libraryDetails(snapshot)
                }
            }
        }
        .detailDestination(item: $selectedItem) { DetailRouterView(item: $0) }
    }

    private func catalogMix(_ snapshot: StatisticsLibrarySnapshot) -> some View {
        let totals = snapshot.videoTotals
        var slices: [StatisticsRatioChart.Slice] = [
            .init(name: String(localized: "search.mobile.movies"), count: totals?.movies ?? snapshot.movies, tint: .blue),
            .init(name: String(localized: "player.episodes"), count: totals?.episodes ?? snapshot.episodes, tint: .violet)
        ]
        if totals == nil && snapshot.otherItems > 0 {
            slices.append(.init(name: String(localized: "stats.library.other"), count: snapshot.otherItems, tint: .amber))
        }
        let title = snapshot.complete || totals != nil
            ? String(localized: "stats.library.composition") : String(localized: "stats.library.partialTitle")
        return StatisticsPanel(title: title, symbol: "square.grid.2x2", tint: .blue) {
            StatisticsRatioChart(slices: slices)
            if let totals {
                LabeledContent("stats.library.videoTotal", value: (totals.movies + totals.episodes).formatted())
                LabeledContent("stats.coverage.series", value: totals.series.formatted())
            } else if snapshot.episodes > 0 {
                LabeledContent("stats.library.distinctSeries", value: snapshot.series.formatted())
                    .font(.subheadline.monospacedDigit())
            }
        }
    }

    private func libraryRows(_ snapshot: StatisticsLibrarySnapshot) -> some View {
        StatisticsRows(items: snapshot.libraries) { library in
            let partial = !library.complete || library.unknownSizes > 0
            let share = snapshot.knownBytes > 0 && (!partial || library.knownBytes > 0)
                ? Double(library.knownBytes) / Double(snapshot.knownBytes) : nil
            let type = LibraryType(rawValue: library.type) ?? .unknown
            StatisticsSummaryRow {
                StatisticsAccentIcon(symbol: symbol(type), tint: type == .tvshows ? .blue : .violet)
                VStack(alignment: .leading, spacing: 3) {
                    Text(library.name).fontWeight(.semibold)
                    if !library.localizedType.isEmpty, library.localizedType.localizedCaseInsensitiveCompare(library.name) != .orderedSame {
                        Text(library.localizedType).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } values: {
                StatisticsValueRow {
                    if library.complete && library.scannedItems == library.totalItems {
                        StatisticsValue(title: "stats.library.itemCount", value: library.totalItems.formatted())
                    } else {
                        StatisticsValue(title: "stats.library.scanned", value: "\(library.scannedItems) / \(library.totalItems)")
                            .accessibilityHint(Text("stats.library.itemCount"))
                    }
                    StatisticsValue(title: "stats.library.fileCount", value: library.versions.formatted())
                    StatisticsValue(title: "detail.tech.size", value: knownSize(library.knownBytes, partial: partial))
                }
                if let share {
                    HStack(spacing: 10) {
                        StatisticsMeter(fraction: share, color: StatisticsTint.blue.color(in: colorScheme))
                        Text(StatisticsFormatting.percent(share)).font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(Text("stats.library.share"))
                            .accessibilityValue(StatisticsFormatting.percent(share))
                    }
                }
            }
        }
    }

    private func symbol(_ type: LibraryType) -> String {
        switch type {
        case .movies: "film"
        case .tvshows: "tv"
        case .books: "book"
        case .homevideos: "video"
        case .boxsets: "square.stack"
        case .playlists: "list.bullet"
        case .music, .unknown: "externaldrive"
        }
    }

    @ViewBuilder private func libraryDetails(_ snapshot: StatisticsLibrarySnapshot) -> some View {
        StatisticsPanel(title: String(localized: "stats.library.genres", defaultValue: "Genres in the catalog"), symbol: "tag", tint: .violet) {
            StatisticsDistribution(values: snapshot.genres, denominator: snapshot.logicalItems, tint: .violet)
            StatisticsNotice(text: String(localized: "stats.library.genreNote", defaultValue:
                "One catalog item can have several genres, so shares can add up to more than 100%. Comparing these shares to viewing needs matching history for the same catalog and period."))
        }
        StatisticsPanelPair {
            StatisticsPanel(title: String(localized: "stats.library.resolution", defaultValue: "Resolution by file version"), symbol: "4k.tv", tint: .blue) {
                StatisticsDistribution(values: snapshot.resolutions, denominator: snapshot.versions, tint: .blue)
            }
            StatisticsPanel(title: String(localized: "stats.library.videoCodecs", defaultValue: "Video codecs"), symbol: "film", tint: .mint) {
                StatisticsDistribution(values: snapshot.videoCodecs, denominator: snapshot.versions, tint: .mint)
            }
        }
        StatisticsPanelPair {
            StatisticsPanel(title: String(localized: "stats.library.audioCodecs", defaultValue: "Audio codecs"), symbol: "waveform", tint: .amber) {
                StatisticsDistribution(values: snapshot.audioCodecs, denominator: snapshot.versions, tint: .amber)
            }
            StatisticsPanel(title: String(localized: "stats.library.audioChannels", defaultValue: "Audio channel counts"), symbol: "hifispeaker.2", tint: .pink) {
                StatisticsDistribution(values: snapshot.audioChannels, denominator: snapshot.versions, tint: .pink)
                StatisticsExplanation(text: String(localized: "stats.library.qualityNote", defaultValue:
                    "Quality uses each unique file version's first video stream and default audio stream (first audio stream fallback). Unknown fields stay unknown."))
            }
        }
        StatisticsPanel(title: String(localized: "stats.library.additions", defaultValue: "Addition dates of current items"), symbol: "calendar.badge.plus", tint: .mint) {
            StatisticsCountChart(values: snapshot.additions, tint: .mint, dates: .day)
            StatisticsNotice(text: String(localized: "stats.library.additionsNote", defaultValue:
                "These are the addition dates of items still present in this snapshot. They do not reconstruct deleted items or historical library size. Storage growth and forecasts require regular server snapshots."))
        }
        if !snapshot.recent.isEmpty {
            StatisticsPanel(title: String(localized: "stats.library.recent", defaultValue: "Recently added"), symbol: "sparkles") {
                StatisticsCatalogRows(items: snapshot.recent, imageService: dependencies.jellyfinImageService) { selectedItem = $0 }
            }
        }
        Text("stats.library.fetched \(snapshot.fetchedAt.formatted(date: .abbreviated, time: .shortened))")
            .font(.footnote).foregroundStyle(.secondary)
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
    private func knownSize(_ value: Int64, partial: Bool) -> String {
        if partial, value == 0 { return "—" }
        return (partial ? "≥ " : "") + bytes(value)
    }
}

private struct StatisticsSnapshotChart: View {
    typealias Point = StatisticsLibraryHistory.Point
    enum Metric: String, CaseIterable {
        case size, items, versions

        var title: String {
            switch self {
            case .size: String(localized: "detail.tech.size")
            case .items: String(localized: "stats.library.shortItems")
            case .versions: String(localized: "stats.library.fileCount")
            }
        }

        func value(_ point: Point) -> Int64? {
            switch self {
            case .size: point.bytes
            case .items: point.items.map { Int64($0) }
            case .versions: point.versions.map { Int64($0) }
            }
        }

        func format(_ value: Int64) -> String {
            self == .size ? StatisticsFormatting.bytes(value) : value.formatted()
        }
    }

    private struct Sample: Identifiable {
        let date: Date
        let value: Int64
        let segment: Int
        var id: Date { date }
    }

    let points: [Point]
    @Environment(\.colorScheme) private var scheme
    @State private var selectedID: String?
    @State private var metric: Metric = .size
    @State private var cursor: Date?

    var body: some View {
        let libraries = Dictionary(grouping: points, by: \.libraryId).values.compactMap(\.last).sorted {
            ($0.name, $0.libraryId) < ($1.name, $1.libraryId)
        }
        let selected = libraries.first(where: { $0.libraryId == selectedID }) ?? libraries.first
        let history = points.filter { $0.libraryId == selected?.libraryId }.sorted { $0.date < $1.date }
        let picker = Binding(get: { selected?.libraryId ?? "" }, set: { selectedID = $0 })
        StatisticsPanel(title: String(localized: "stats.library.snapshotHistory"),
                        symbol: "chart.line.uptrend.xyaxis", tint: .blue) {
            if libraries.count > 1 {
                statisticsGlassMenu(selected: false) {
                    Picker("stats.server.library", selection: picker) {
                        ForEach(libraries) { library in Text(library.name).tag(library.libraryId) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    HStack(spacing: 6) {
                        Text(selected?.name ?? "—")
                        Image(systemName: "chevron.down").font(.caption2.bold())
                    }
                }
                .accessibilityLabel(Text("stats.server.library"))
                .accessibilityValue(selected?.name ?? "—")
            } else if let selected {
                Text(selected.name).font(.headline)
            }
            Picker("stats.library.metric", selection: $metric) {
                ForEach(Metric.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            timeline(samples(history))
            Text("stats.library.snapshotHistoryNote").font(.footnote).foregroundStyle(.secondary)
        }
        .onChange(of: selectedID) { cursor = nil }
        .onChange(of: metric) { cursor = nil }
    }

    private func samples(_ history: [Point]) -> [Sample] {
        var segment = 0
        var result = [Sample]()
        for point in history {
            guard let value = metric.value(point), value >= 0 else { segment += 1; continue }
            if result.last?.date == point.date { result.removeLast() }
            result.append(.init(date: point.date, value: value, segment: segment))
        }
        return result
    }

    @ViewBuilder private func timeline(_ samples: [Sample]) -> some View {
        if let first = samples.first, let last = samples.last {
            let focus = cursor.flatMap { date in
                samples.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
            } ?? last
            let change = focus.value - first.value
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(metric.format(focus.value)).font(.system(.title2, design: .rounded, weight: .bold))
                Spacer(minLength: 0)
                if focus.date != first.date {
                    Text((change > 0 ? "+" : change < 0 ? "−" : "") + metric.format(abs(change)))
                        .foregroundStyle((change < 0 ? StatisticsTint.amber : .mint).color(in: scheme))
                        .font(.subheadline.bold())
                }
            }
            .monospacedDigit()
            Text(first.date == focus.date ? first.date.formatted(date: .abbreviated, time: .shortened)
                : (first.date..<focus.date).formatted(date: .abbreviated, time: .omitted))
                .font(.caption).foregroundStyle(.secondary)
            if samples.count > 1 {
                plot(samples, focus: focus)
            } else {
                Text("stats.library.singleSample").font(.subheadline).foregroundStyle(.secondary)
            }
        } else {
            Text("stats.value.unavailable").foregroundStyle(.secondary)
        }
    }

    private func plot(_ samples: [Sample], focus: Sample) -> some View {
        let color = StatisticsTint.blue.color(in: scheme)
        let low = Double(samples.map(\.value).min() ?? 0)
        let high = Double(samples.map(\.value).max() ?? 0)
        let pad = max(1, max((high - low) * 0.15, high * 0.015))
        let floor = max(0, low - pad)
        return Chart(samples) { point in
            let x = PlottableValue.value("stats.history.date", point.date)
            let y = PlottableValue.value(metric.title, Double(point.value))
            let series = PlottableValue.value("Segment", point.segment)
            AreaMark(x: x, yStart: .value(metric.title, floor), yEnd: y, series: series)
                .foregroundStyle(.linearGradient(colors: [color.opacity(0.35), color.opacity(0.02)],
                                                 startPoint: .top, endPoint: .bottom))
                .accessibilityHidden(true)
            LineMark(x: x, y: y, series: series)
                .lineStyle(StrokeStyle(lineWidth: 2.5, lineJoin: .round))
                .foregroundStyle(color)
                .accessibilityValue(metric.format(point.value))
            if samples.count <= 24 || point.id == focus.id {
                PointMark(x: x, y: y).symbolSize(point.id == focus.id ? 70 : 20)
                    .foregroundStyle(color).accessibilityHidden(true)
            }
        }
        .chartYScale(domain: floor...(high + pad))
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { tick in
                AxisGridLine()
                AxisValueLabel {
                    if let value = tick.as(Double.self), let whole = Int64(exactly: value), whole >= 0 {
                        Text(metric.format(whole))
                    }
                }
            }
        }
        #if !os(tvOS)
        .chartXSelection(value: $cursor)
        #endif
        .frame(height: 195)
    }
}

struct StatisticsPersonalSourceNotice: View {
    let traffic: StatisticsDashboardPage<StatisticsDashboardTraffic>?
    let trafficFailed: Bool
    let statistics: StatisticsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            StatisticsNotice(text: String(localized: "stats.personal.sourceNote"))
            if let traffic {
                StatisticsDashboardTrafficView(page: traffic)
            } else if !statistics.isLoading {
                StatisticsPanel(title: String(localized: "stats.personal.traffic", defaultValue: "Your traffic"), symbol: "arrow.up.arrow.down.circle", tint: .blue) {
                    if trafficFailed {
                        StatisticsNotice(text: StatisticsFailure.connection.message, symbol: "exclamationmark.triangle")
                    } else {
                        Text("stats.personal.trafficMissing").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            StatisticsPanel(title: String(localized: "stats.personal.ranking", defaultValue: "Hours leaderboard"), symbol: "trophy", tint: .amber) {
                if let combined = statistics.leaderboardCombined {
                    StatisticsLeaderboardContent(model: statistics, combined: combined)
                } else if statistics.isLoading {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Text("stats.personal.rankingMissing").font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct StatisticsTrophy: View {
    let rank: Int
    @Environment(\.colorScheme) private var scheme

    private var color: Color {
        switch rank {
        case 1: scheme == .dark ? Color(red: 1, green: 0.81, blue: 0.29) : Color(red: 0.72, green: 0.48, blue: 0)
        case 2: scheme == .dark ? Color(red: 0.8, green: 0.86, blue: 0.95) : Color(red: 0.37, green: 0.44, blue: 0.55)
        default: scheme == .dark ? Color(red: 0.96, green: 0.62, blue: 0.39) : Color(red: 0.68, green: 0.33, blue: 0.14)
        }
    }

    var body: some View {
        Image(systemName: "trophy.fill")
            .font(.title3.bold())
            .foregroundStyle(color.gradient)
            .frame(width: 40, height: 40)
            .background(color.opacity(0.13).gradient, in: .circle)
            .overlay { Circle().strokeBorder(color.opacity(0.3), lineWidth: 1) }
            .accessibilityLabel(Text("stats.leaderboard.rank \(rank)"))
    }
}

private struct StatisticsLeaderboardContent: View {
    @Environment(\.colorScheme) private var scheme
    let model: StatisticsViewModel
    let combined: Bool
    @State private var period: StatisticsLeaderboardPeriod = .all
    @State private var board: StatisticsLeaderboard?
    @State private var failed = false
    @State private var reload = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            statisticsGlassMenu(selected: period != .all) {
                Picker("stats.period.title", selection: $period) {
                    ForEach(StatisticsLeaderboardPeriod.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                StatisticsPeriodLabel(title: period == .all ? String(localized: "stats.period.allShort") : period.title)
            }
            .accessibilityLabel(Text("stats.period.title"))
            .accessibilityValue(period.title)
            if let board, board.period == period {
                if board.rows.isEmpty {
                    Text("stats.leaderboard.empty").foregroundStyle(.secondary)
                }
                let best = board.rows.map(\.hours).max() ?? 0
                VStack(spacing: 6) {
                    ForEach(Array(board.rows.enumerated()), id: \.offset) { _, row in
                        rankRow(row, best: best)
                    }
                }
                StatisticsNotice(text: String(localized: "stats.leaderboard.ties", defaultValue:
                    "Hours are shown in descending order. Equal viewing times rounded down to whole minutes share a place."))
                if combined {
                    StatisticsNotice(text: String(localized: "stats.leaderboard.coverage", defaultValue:
                        "The ranking uses recorded durations for content available to this profile. Coverage can vary across the period."))
                }
            } else if failed {
                StatisticsNotice(text: StatisticsFailure.connection.message)
                Button("stats.error.retry") { reload = UUID() }
            } else {
                ProgressView()
            }
        }
        .task(id: "\(period.rawValue):\(combined):\(reload):\(model.requiresRevalidation)") {
            guard !model.requiresRevalidation else { return }
            failed = false
            board = nil
            do {
                board = try await model.leaderboard(period)
                if board == nil, !Task.isCancelled { failed = true }
            } catch is CancellationError {
                // Changing profile or period cancels the previous view's request.
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    private func rankRow(_ row: StatisticsLeaderboard.Row, best: Double) -> some View {
        let own = row.isYou == true
        let color = (own ? StatisticsTint.blue : .violet).color(in: scheme)
        return HStack(spacing: 12) {
            if row.rank <= 3 {
                StatisticsTrophy(rank: row.rank).accessibilityHidden(true)
            } else {
                Image(systemName: "person.fill").foregroundStyle(.secondary)
                    .frame(width: 40, height: 40).background(.primary.opacity(0.05), in: .circle)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 9) {
                ViewThatFits(in: .horizontal) {
                    HStack { placement(row); Spacer(minLength: 4); hours(row) }
                    VStack(alignment: .leading, spacing: 3) { placement(row); hours(row) }
                }
                StatisticsMeter(fraction: best > 0 ? row.hours / best : 0, color: color)
            }
        }
        .padding(11)
        .background(color.opacity(own ? 0.13 : 0.035), in: .rect(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(color.opacity(own ? 0.52 : 0), lineWidth: 1) }
        .accessibilityElement(children: .combine)
        #if os(tvOS)
        .focusable()
        #endif
    }

    private func placement(_ row: StatisticsLeaderboard.Row) -> some View {
        HStack(spacing: 6) {
            Text("stats.leaderboard.rank \(row.rank)").font(.subheadline.weight(.semibold))
            if row.isYou == true {
                Text("stats.leaderboard.you").font(.caption.bold())
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(StatisticsTint.blue.color(in: scheme).opacity(0.18), in: .capsule)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func hours(_ row: StatisticsLeaderboard.Row) -> some View {
        Text("stats.leaderboard.accessibleHours \(row.hours.formatted(.number.precision(.fractionLength(0...2))))")
            .font(.system(.headline, design: .rounded, weight: .bold)).monospacedDigit()
    }
}

struct StatisticsLibraryCoverageView: View {
    let model: StatisticsViewModel
    var personalSource: WatchStatsViewModel?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false
    @State private var result: StatisticsCoverageData?
    @State private var unavailable = false
    @State private var failed = false
    @State private var retry = 0

    private var personal: Bool { personalSource != nil }
    private var active: Bool { visible && scenePhase == .active && !model.requiresRevalidation }

    var body: some View {
        StatisticsPanel(title: personal ? String(localized: "stats.coverage.title") : String(localized: "stats.coverage.server"),
                        symbol: "checkmark.circle", tint: .mint) {
            if let result {
                coverage(result)
                StatisticsExplanation(text: personal ? String(localized: "stats.coverage.rules")
                                      : String(localized: "stats.coverage.serverRules"))
            } else if unavailable {
                Text("stats.coverage.missing").font(.subheadline).foregroundStyle(.secondary)
            } else if failed {
                Text("stats.error.generic").foregroundStyle(.secondary)
                Button("stats.error.retry") { retry += 1 }.buttonStyle(.glass).foregroundStyle(.primary)
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 65)
            }
            if !personal { StatisticsViewerComparison(model: model) }
        }
        .onScrollVisibilityChange(threshold: 0.08) { visible = $0 }
        .task(id: "\(active):\(model.coverageRequest):\(retry)") {
            guard active, !unavailable else { return }
            if !personal && result != nil { return }
            failed = false
            do {
                try await Task.sleep(for: .milliseconds(300))
                let value = try await model.coverage(personalSource: personalSource)
                try Task.checkCancellation()
                result = value
                unavailable = value == nil
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { result = nil; failed = true }
            }
        }
    }

    @ViewBuilder private func coverage(_ result: StatisticsCoverageData) -> some View {
        switch result {
        case .report(let report):
            if let movies = report.coverage?.first(where: { $0.kind == "Movie" }),
               let series = report.coverage?.first(where: { $0.kind == "Series" }) {
                charts(movies: movies.counts, series: series.counts)
            }
            if let stamp = report.capturedUtcMs {
                let date = Date(timeIntervalSince1970: Double(stamp) / 1000)
                Text("stats.coverage.snapshot \(date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            notices(partial: report.capped == true, unlinked: report.episodesWithoutSeries ?? 0)
        case .scan(let scan):
            charts(movies: scan.movies, series: scan.series)
            Text("stats.coverage.scanned \(scan.scanned) \(scan.availableItems)")
                .font(.footnote).foregroundStyle(.secondary)
            notices(partial: !scan.complete, unlinked: scan.episodesWithoutSeries)
        }
    }

    @ViewBuilder private func notices(partial: Bool, unlinked: Int) -> some View {
        if partial { StatisticsNotice(text: String(localized: "stats.coverage.partial")) }
        if unlinked > 0 {
            Text("stats.coverage.unlinked \(unlinked)").font(.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func charts(movies: WatchCoverageCounts, series: WatchCoverageCounts) -> some View {
        if let combined = movies.combining(series), combined.total > 0 {
            VStack(alignment: .leading, spacing: 10) {
                Text("stats.coverage.titles").font(.subheadline.weight(.semibold))
                HStack(spacing: 12) {
                    share("stats.coverage.completed", count: combined.completed, total: combined.total, tint: .mint)
                    share("stats.coverage.remaining", count: combined.notStarted + combined.inProgress, total: combined.total, tint: .blue)
                    if combined.unknown > 0 {
                        share("stats.coverage.unknown", count: combined.unknown, total: combined.total, tint: .neutral)
                    }
                }
            }
            Divider()
        }
        StatisticsPanelPair {
            counts(movies, title: "search.mobile.movies")
            counts(series, title: "stats.coverage.series")
        }
    }

    private func share(_ label: LocalizedStringKey, count: Int, total: Int, tint: StatisticsTint) -> some View {
        let fraction = Double(count) / Double(total)
        return VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(StatisticsFormatting.percent(fraction)).font(.system(.title2, design: .rounded, weight: .bold))
                .monospacedDigit().foregroundStyle(tint.color(in: scheme))
            Text("\(count) / \(total)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func counts(_ value: WatchCoverageCounts, title: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Text(value.total, format: .number).monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityLabel(Text("stats.coverage.denominator"))
                    .accessibilityValue(value.total.formatted())
            }
            StatisticsRatioChart(slices: coverageSlices(value))
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
        #if os(tvOS)
        .focusable()
        #endif
    }

    private func coverageSlices(_ value: WatchCoverageCounts) -> [StatisticsRatioChart.Slice] {
        var slices: [StatisticsRatioChart.Slice] = [
            .init(name: String(localized: "stats.coverage.completed", defaultValue: "Completed"), count: value.completed, tint: .mint),
            .init(name: String(localized: "stats.coverage.inProgress", defaultValue: "In progress"), count: value.inProgress, tint: .amber),
            .init(name: String(localized: "stats.coverage.notStarted", defaultValue: "Not started"), count: value.notStarted, tint: .blue)
        ]
        if value.unknown > 0 {
            slices.append(.init(name: String(localized: "stats.coverage.unknown", defaultValue: "Unknown"), count: value.unknown, tint: .neutral))
        }
        return slices
    }
}

private struct StatisticsViewerComparison: View {
    let model: StatisticsViewModel
    @State private var expanded = false
    @State private var rows: [StatisticsViewerCoverage]?
    @State private var failed = false
    @State private var retry = 0
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Divider()
        Button { expanded.toggle() } label: {
            HStack {
                Label("stats.coverage.viewers", systemImage: "person.2")
                Spacer()
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
            }
            .contentShape(Rectangle())
        }
        .font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
        .task(id: "\(expanded):\(retry):\(model.requiresRevalidation):\(model.coverageRequest)") {
            guard expanded, rows == nil, !model.requiresRevalidation else { return }
            failed = false
            do { rows = try await model.viewerCoverage() }
            catch is CancellationError { return }
            catch { if !Task.isCancelled { failed = true } }
        }
        if expanded { comparison }
    }

    @ViewBuilder private var comparison: some View {
        Text("stats.coverage.viewerRules").font(.footnote).foregroundStyle(.secondary)
        if let rows {
            if rows.isEmpty { Text("stats.value.unavailable").foregroundStyle(.secondary) }
            ForEach(rows) { row in
                HStack(spacing: 10) {
                    StatisticsUserAvatar(userID: row.id, name: row.user.name, users: [row.user])
                    VStack(alignment: .leading, spacing: 5) {
                        Text(row.user.name).font(.subheadline.weight(.medium))
                        if let fraction = row.fraction, let count = row.played, let total = row.total {
                            StatisticsMeter(fraction: fraction, color: StatisticsTint.mint.color(in: scheme))
                            Text("\(count) / \(total)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        } else if row.total == 0 {
                            Text("stats.coverage.noItems").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    Text(row.fraction.map { StatisticsFormatting.percent($0) } ?? "—")
                        .font(.headline.monospacedDigit())
                }
                .accessibilityElement(children: .combine)
                #if os(tvOS)
                .focusable()
                #endif
            }
        } else if failed {
            Button("stats.error.retry") { retry += 1 }.foregroundStyle(.primary)
        } else {
            ProgressView().frame(maxWidth: .infinity)
        }
    }
}
