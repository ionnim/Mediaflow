import SwiftUI
import Charts

struct StatisticsLibraryView: View {
    let snapshot: StatisticsLibrarySnapshot?
    var history: StatisticsLibraryHistory?
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedItem: JellyfinItem?
    @State private var historyLibrary: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if let snapshot, snapshot.libraries.isEmpty {
                ContentUnavailableView("stats.library.empty", systemImage: "externaldrive")
            } else if let snapshot {
                VStack(alignment: .leading, spacing: 24) {
                    StatisticsMetricGrid(metrics: [
                        .init(title: String(localized: "stats.library.logical", defaultValue: "Scanned catalog items"), value: String(snapshot.logicalItems), symbol: "rectangle.stack"),
                        .init(title: String(localized: "stats.library.metadataBytes", defaultValue: "Known file sizes"), value: knownSize(snapshot.knownBytes, partial: !snapshot.complete || snapshot.unknownSizes > 0), symbol: "internaldrive", tint: .blue),
                        .init(title: String(localized: "stats.library.versions", defaultValue: "Unique file versions"), value: String(snapshot.versions), symbol: "square.on.square", tint: .mint),
                        .init(title: String(localized: "stats.library.moviesEpisodes", defaultValue: "Movies / episodes"), value: "\(snapshot.movies) / \(snapshot.episodes)", symbol: "film.stack", tint: .pink)
                    ])
                    if !snapshot.complete {
                        StatisticsNotice(text: String(localized: "stats.library.capped", defaultValue:
                            "Partial snapshot: the scan stops at 20,000 items. File sizes, genres and quality cover scanned items only. Library item totals are returned by Jellyfin."), symbol: "exclamationmark.triangle")
                    }
                    StatisticsNotice(text: String(localized: "stats.library.unknownSizes", defaultValue:
                        "Items or file versions without a known size: \(snapshot.unknownSizes). The displayed size is a lower bound from metadata, not used or free disk space."))
                    StatisticsPanel(title: String(localized: "stats.server.library", defaultValue: "Library"), symbol: "externaldrive") {
                        libraryRows(snapshot)
                        StatisticsNotice(text: String(localized: "stats.library.countRules", defaultValue:
                            "This snapshot covers libraries available to this profile. Catalog items exclude folders and virtual entries. Alternative media sources count as file versions. Identical paths (source ID fallback) are counted once across libraries and assigned to the first library by name. Sizes come from Jellyfin metadata; filesystem links, remote sources and physical disk allocation are not verified."))
                    }
                    libraryDetails(snapshot)
                }
            }
            if let history, !history.points.isEmpty { historyChart(history.points) }
        }
        .detailDestination(item: $selectedItem) { DetailRouterView(item: $0) }
    }

    private func historyChart(_ points: [StatisticsLibraryHistory.Point]) -> some View {
        let libraries = Dictionary(grouping: points, by: \.libraryId).values.compactMap(\.last).sorted {
            ($0.name, $0.libraryId) < ($1.name, $1.libraryId)
        }
        let selected = libraries.first(where: { $0.libraryId == historyLibrary }) ?? libraries.first
        let samples = points.filter { $0.libraryId == selected?.libraryId }
        let picker = Binding(get: { selected?.libraryId ?? "" }, set: { historyLibrary = $0 })
        let pointsWithSize = samples.filter { $0.bytes != nil }
        return StatisticsPanel(title: String(localized: "stats.library.snapshotHistory", defaultValue: "Library history"),
                               symbol: "chart.line.uptrend.xyaxis", tint: .blue) {
            if libraries.count > 1 {
                Picker("stats.server.library", selection: picker) {
                    ForEach(libraries) { library in Text(library.name).tag(library.libraryId) }
                }
            } else if let selected {
                Text(selected.name).font(.headline)
            }
            if !pointsWithSize.isEmpty {
                Chart(pointsWithSize) { point in
                    if let bytes = point.bytes {
                        LineMark(x: .value("stats.history.date", point.date), y: .value("stats.traffic.bytes", Double(bytes)))
                            .foregroundStyle(StatisticsTint.blue.color(in: colorScheme))
                            .symbol(Circle())
                            .accessibilityValue(StatisticsFormatting.bytes(bytes))
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine()
                        AxisValueLabel {
                            if let bytes = value.as(Double.self) { Text(StatisticsFormatting.bytes(Int64(exactly: bytes))) }
                        }
                    }
                }
                .frame(height: 190)
            }
            if let first = samples.first, let last = samples.last {
                LabeledContent("stats.history.firstRecord", value: first.date.formatted(date: .abbreviated, time: .omitted))
                LabeledContent("stats.history.lastRecord", value: last.date.formatted(date: .abbreviated, time: .omitted))
                if let items = last.items { LabeledContent("stats.library.itemCount", value: items.formatted()) }
                if let versions = last.versions { LabeledContent("stats.library.versions", value: versions.formatted()) }
            }
            StatisticsNotice(text: String(localized: "stats.library.snapshotHistoryNote", defaultValue:
                "Each point is a saved size for this library. Days without a recorded size have no point. Snapshot coverage and counting rules can vary over time."))
        }
    }

    @ViewBuilder private func libraryRows(_ snapshot: StatisticsLibrarySnapshot) -> some View {
        #if os(tvOS)
        libraryCards(snapshot)
        #else
        if sizeClass == .compact { libraryCards(snapshot) }
        else {
            Table(snapshot.libraries) {
                TableColumn("stats.server.library") { Text($0.name) }.width(min: 120, ideal: 180)
                TableColumn("stats.library.type") { Text($0.localizedType) }.width(min: 80, ideal: 110)
                TableColumn("stats.library.itemCount") { Text($0.totalItems, format: .number).monospacedDigit() }.width(min: 80, ideal: 95)
                TableColumn("stats.library.scanned") { Text("\($0.scannedItems) / \($0.totalItems)").monospacedDigit() }.width(min: 95, ideal: 110)
                TableColumn("stats.library.fileCount") { Text($0.versions, format: .number).monospacedDigit() }.width(min: 60, ideal: 75)
                TableColumn("detail.tech.size") { Text(knownSize($0.knownBytes, partial: !$0.complete || $0.unknownSizes > 0)).monospacedDigit() }.width(min: 80, ideal: 100)
                TableColumn("stats.library.share") { row in
                    VStack(alignment: .leading, spacing: 5) {
                        let share = snapshot.knownBytes > 0 ? Double(row.knownBytes) / Double(snapshot.knownBytes) : nil
                        Text(StatisticsFormatting.percent(share)).monospacedDigit()
                        if let share { StatisticsMeter(fraction: share, color: StatisticsTint.blue.color(in: colorScheme)) }
                    }
                }.width(min: 55, ideal: 65)
            }
            .frame(height: min(660, CGFloat(snapshot.libraries.count) * 55 + 46))
        }
        #endif
    }

    private func libraryCards(_ snapshot: StatisticsLibrarySnapshot) -> some View {
        ForEach(snapshot.libraries) { library in
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(library.name).font(.headline)
                    Spacer()
                    Text(knownSize(library.knownBytes, partial: !library.complete || library.unknownSizes > 0)).monospacedDigit()
                }
                Text(library.localizedType).font(.caption).foregroundStyle(.secondary)
                LabeledContent("stats.library.itemCount", value: String(library.totalItems))
                LabeledContent("stats.library.scanned", value: "\(library.scannedItems) / \(library.totalItems)")
                LabeledContent("stats.library.versions", value: String(library.versions))
                if snapshot.knownBytes > 0 {
                    let share = Double(library.knownBytes) / Double(snapshot.knownBytes)
                    HStack {
                        StatisticsMeter(fraction: share, color: StatisticsTint.blue.color(in: colorScheme))
                        Text(StatisticsFormatting.percent(share)).monospacedDigit()
                    }
                }
            }
            .font(.subheadline)
            .padding(.vertical, 8)
            .accessibilityElement(children: .combine)
            #if os(tvOS)
            .focusable()
            #endif
            Divider()
        }
    }

    @ViewBuilder private func libraryDetails(_ snapshot: StatisticsLibrarySnapshot) -> some View {
        LazyVGrid(columns: [.init(.adaptive(minimum: chartWidth), alignment: .top)], spacing: 24) {
            StatisticsPanel(title: String(localized: "stats.library.genres", defaultValue: "Genres in the catalog"), symbol: "tag", tint: .violet) {
                StatisticsDistribution(values: snapshot.genres, denominator: snapshot.logicalItems, tint: .violet)
                StatisticsNotice(text: String(localized: "stats.library.genreNote", defaultValue:
                    "One catalog item can have several genres, so shares can add up to more than 100%. Comparing these shares to viewing needs matching history for the same catalog and period."))
            }
            StatisticsPanel(title: String(localized: "stats.library.resolution", defaultValue: "Resolution by file version"), symbol: "4k.tv", tint: .blue) {
                StatisticsDistribution(values: snapshot.resolutions, tint: .blue)
            }
            StatisticsPanel(title: String(localized: "stats.library.videoCodecs", defaultValue: "Video codecs"), symbol: "film", tint: .mint) {
                StatisticsDistribution(values: snapshot.videoCodecs, tint: .mint)
            }
            StatisticsPanel(title: String(localized: "stats.library.audioCodecs", defaultValue: "Audio codecs"), symbol: "waveform", tint: .amber) {
                StatisticsDistribution(values: snapshot.audioCodecs, tint: .amber)
            }
            StatisticsPanel(title: String(localized: "stats.library.audioChannels", defaultValue: "Audio channel counts"), symbol: "hifispeaker.2", tint: .pink) {
                StatisticsDistribution(values: snapshot.audioChannels, tint: .pink)
                StatisticsNotice(text: String(localized: "stats.library.qualityNote", defaultValue:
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
                ForEach(snapshot.recent) { item in
                    CollectionItemRow(item: item, imageURL: dependencies.jellyfinImageService.posterURL(for: item, maxWidth: ImageWidth.thumbnail),
                                      onSelect: { selectedItem = item })
                }
            }
        }
        StatisticsPanel(title: String(localized: "stats.library.watchCoverage", defaultValue: "Viewing coverage and storage insights"), symbol: "eye") {
            StatisticsNotice(text: String(localized: "stats.library.futureNote", defaultValue:
                "Your own movie and episode coverage is available in Your statistics. Server-wide completed/in-progress/not-started coverage requires playback intervals or per-user state with an explicit denominator. Duplicate candidates, long-unwatched content, series marathons and storage forecasts need a continuous source; this screen only reads library data."))
        }
        Text("stats.library.fetched \(snapshot.fetchedAt.formatted(date: .abbreviated, time: .shortened))")
            .font(.footnote).foregroundStyle(.secondary)
    }
    private var chartWidth: CGFloat {
        #if os(tvOS)
        460
        #else
        310
        #endif
    }
    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
    private func knownSize(_ value: Int64, partial: Bool) -> String {
        if partial, value == 0 { return "—" }
        return (partial ? "≥ " : "") + bytes(value)
    }
}

struct StatisticsPersonalSourceNotice: View {
    let traffic: StatisticsDashboardPage<StatisticsDashboardTraffic>?
    let trafficFailed: Bool
    let statistics: StatisticsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            StatisticsNotice(text: String(localized: "stats.personal.sourceNote", defaultValue:
                "Source: your current Jellyfin UserData on this server. Watch time is an estimate from runtime × play count for played items. Recently watched shows each item's latest recorded play, not a session history. Period totals cannot be recovered from these fields."))
            if let traffic {
                StatisticsDashboardTrafficView(page: traffic, personal: true)
            } else {
                StatisticsPanel(title: String(localized: "stats.personal.traffic", defaultValue: "Your traffic"), symbol: "network") {
                    if trafficFailed {
                        StatisticsNotice(text: StatisticsFailure.connection.message, symbol: "exclamationmark.triangle")
                    } else {
                        Text("stats.personal.trafficMissing").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
            StatisticsPanel(title: String(localized: "stats.personal.ranking", defaultValue: "Hours leaderboard"), symbol: "trophy") {
                if let combined = statistics.leaderboardCombined {
                    StatisticsLeaderboardContent(model: statistics, combined: combined)
                } else {
                    Text("stats.personal.rankingMissing").font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
    }
}

private struct StatisticsLeaderboardContent: View {
    let model: StatisticsViewModel
    let combined: Bool
    @State private var period: StatisticsLeaderboardPeriod = .all
    @State private var board: StatisticsLeaderboard?
    @State private var failed = false
    @State private var reload = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("stats.period.title", selection: $period) {
                ForEach(StatisticsLeaderboardPeriod.allCases) { Text($0.title).tag($0) }
            }
            if let board, board.period == period {
                if board.rows.isEmpty {
                    Text("stats.leaderboard.empty").foregroundStyle(.secondary)
                }
                ForEach(Array(board.rows.enumerated()), id: \.offset) { _, row in
                    HStack {
                        if row.rank <= 3 {
                            Image(systemName: row.rank == 1 ? "trophy.fill" : "medal.fill")
                                .foregroundStyle(row.rank == 1 ? Color.yellow : row.rank == 2 ? Color.gray : Color.orange)
                                .accessibilityHidden(true)
                        }
                        Text("stats.leaderboard.rank \(row.rank)")
                        if row.isYou == true { Text("stats.leaderboard.you").fontWeight(.semibold) }
                        Spacer()
                        Text(row.hours.formatted(.number.precision(.fractionLength(0...2))))
                            .monospacedDigit()
                            .accessibilityLabel(Text("stats.leaderboard.accessibleHours \(row.hours.formatted(.number.precision(.fractionLength(0...2))))"))
                    }
                    .padding(10)
                    .background(.primary.opacity(row.isYou == true ? 0.10 : 0), in: .rect(cornerRadius: 10))
                    .accessibilityElement(children: .combine)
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
        .task(id: "\(period.rawValue):\(combined):\(reload)") {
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
}

struct StatisticsPersonalCoverageView: View {
    let model: WatchStatsViewModel
    @State private var loadTask: Task<Void, Never>?

    var body: some View {
        StatisticsPanel(title: String(localized: "stats.coverage.title", defaultValue: "Your library progress"), symbol: "checkmark.circle") {
            if let coverage = model.coverage {
                LazyVGrid(columns: [.init(.adaptive(minimum: 320), alignment: .top)], spacing: 22) {
                    counts(coverage.movies, title: "stats.movies")
                    counts(coverage.series, title: "stats.coverage.series")
                }
                Text("stats.coverage.scanned \(coverage.scanned) \(coverage.availableItems)")
                    .font(.footnote).foregroundStyle(.secondary)
                if !coverage.complete {
                    StatisticsNotice(text: String(localized: "stats.coverage.partial", defaultValue:
                        "Partial scan: movie counts refer only to scanned items. Series completion remains unknown until every available episode is scanned."))
                }
                if coverage.episodesWithoutSeries > 0 {
                    Text("stats.coverage.unlinked \(coverage.episodesWithoutSeries)").font(.footnote).foregroundStyle(.secondary)
                }
            } else if model.isLoadingCoverage {
                ProgressView()
            } else {
                if model.coverageError { Text("stats.error.generic").foregroundStyle(.secondary) }
                Button("stats.coverage.load") { loadTask = Task { await model.loadCoverage() } }
                    .foregroundStyle(.primary)
            }
            StatisticsNotice(text: String(localized: "stats.coverage.rules", defaultValue:
                "Current state of movies and series with at least one episode available to you on this server. Completed uses Jellyfin's played flag; in progress uses a saved position or played episodes. A series is complete only when all its available episodes are played. Virtual episodes are excluded. This is library state, not session history."))
        }
        .onDisappear { loadTask?.cancel() }
    }

    private func counts(_ value: WatchCoverageCounts, title: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            LabeledContent("stats.coverage.denominator", value: String(value.total))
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
