import SwiftUI
import MapKit
import Charts

struct StatisticsLiveView: View {
    let model: StatisticsViewModel

    var body: some View {
        if let streams = model.streams {
            VStack(alignment: .leading, spacing: 24) {
                StatisticsMetricGrid(metrics: [
                    .init(title: String(localized: "stats.live.streams", defaultValue: "Active streams"), value: String(streams.count), symbol: "play.rectangle"),
                    .init(title: String(localized: "stats.live.playing", defaultValue: "Playing"), value: String(streams.filter { $0.paused == false }.count), symbol: "play.fill", tint: .blue),
                    .init(title: String(localized: "stats.live.paused", defaultValue: "Paused"), value: String(streams.filter { $0.paused == true }.count), symbol: "pause.fill", tint: .amber),
                    .init(title: "Direct Play", value: String(streams.filter { $0.method == .directPlay }.count), symbol: "checkmark.circle", tint: .mint)
                ])
                HStack {
                    if let updatedAt = model.updatedAt {
                        Text("stats.live.updated \(updatedAt.formatted(date: .omitted, time: .standard))")
                    }
                    Spacer()
                    Text(model.failure != nil ? "stats.live.stale" : "stats.live.refreshInterval")
                }
                .font(.footnote).foregroundStyle(.secondary)

                if streams.isEmpty {
                    StatisticsUnavailable(title: String(localized: "stats.live.empty", defaultValue: "No active streams"),
                        message: String(localized: "stats.live.emptyNote", defaultValue: "Jellyfin is not reporting any playing content on this server."), symbol: "tv")
                        .accessibilityIdentifier("statistics.live.empty")
                } else {
                    StatisticsSessionPosters(model: model, itemIDs: streams.compactMap(\.itemID)) { posters in
                        LazyVGrid(columns: [.init(.adaptive(minimum: cardWidth), alignment: .top)], spacing: 18) {
                            ForEach(streams) { stream in
                                let key = stream.itemID.flatMap(JellyfinStatisticsService.posterItemKey)
                                StatisticsStreamCard(stream: stream, poster: key.flatMap { posters[$0] })
                            }
                        }
                    }
                }
                StatisticsPanel(title: String(localized: "stats.live.map", defaultValue: "Stream locations"), symbol: "map") {
                    Map(initialPosition: .region(MKCoordinateRegion(center: .init(latitude: 25, longitude: 0),
                        span: .init(latitudeDelta: 130, longitudeDelta: 300))), interactionModes: [])
                        .mapStyle(.standard(pointsOfInterest: .excludingAll, showsTraffic: false))
                        .frame(height: 230)
                        .clipShape(.rect(cornerRadius: 16))
                        .overlay {
                            Text("stats.live.mapNoLocations")
                                .font(.subheadline)
                                .multilineTextAlignment(.center)
                                .padding(16)
                                .background(.regularMaterial, in: .rect(cornerRadius: 16))
                                .padding()
                        }
                        .allowsHitTesting(false)
                        .accessibilityLabel(Text("stats.live.mapNoLocations"))
                    StatisticsNotice(text: String(localized: "stats.live.mapPrivacy", defaultValue:
                        "Jellyfin does not supply city or region coordinates. Local connections are identified on this device. Remote IP addresses are never sent to a geolocation service. A city-level source is needed for map pins."))
                }
                StatisticsNotice(text: String(localized: "stats.live.sourceNote", defaultValue:
                    "Source: Jellyfin active sessions, including other clients. Position is the last client report, not active watch time. Missing reports may leave a stale session; a closed Mediaflow does not collect history."))
            }
        }
    }
    private var cardWidth: CGFloat {
        #if os(tvOS)
        470
        #else
        300
        #endif
    }
}

private struct StatisticsStreamCard: View {
    let stream: StatisticsLiveStream
    let poster: URL?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        StatisticsPanel(title: stream.userName ?? String(localized: "stats.user.unknown", defaultValue: "Unknown user"),
                        symbol: "person.crop.circle", tint: .blue) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 14) {
                    StatisticsPoster(url: poster, width: 72)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(stream.title).font(.title3.bold()).fixedSize(horizontal: false, vertical: true)
                        if let subtitle = stream.subtitle { Text(subtitle).foregroundStyle(.secondary) }
                        Label(statusTitle, systemImage: statusSymbol).foregroundStyle(.secondary)
                        StatisticsMethodBadge(method: stream.method)
                    }
                }
                if let progress = stream.progress {
                    StatisticsMeter(fraction: progress, color: StatisticsTint.blue.color(in: colorScheme))
                    HStack {
                        Text(StatisticsFormatting.duration(stream.positionTicks.map { max(0, $0) / 10_000_000 }))
                        Spacer()
                        Text(StatisticsFormatting.percent(progress))
                        Spacer()
                        Text(StatisticsFormatting.duration(stream.runtimeTicks.map { $0 / 10_000_000 }))
                    }
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                } else {
                    Text("stats.live.noProgress").font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                LabeledContent("stats.live.client", value: stream.client ?? "—")
                LabeledContent("stats.live.device", value: stream.device ?? "—")
                LabeledContent(stream.bitrateIsSource ? "stats.live.sourceBitrate" : "stats.live.streamBitrate",
                               value: StatisticsFormatting.bitrate(stream.bitrate))
                Label(stream.network.title, systemImage: stream.network == .local ? "network" : "location.slash")
                    .foregroundStyle(.secondary)
                if let checkIn = stream.lastCheckIn {
                    Text("stats.live.lastReport \(checkIn.formatted(date: .abbreviated, time: .standard))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
            .accessibilityElement(children: .combine)
        }
        #if os(tvOS)
        .focusable()
        #endif
    }

    private var statusSymbol: String {
        switch stream.paused {
        case true: "pause.circle"
        case false: "play.circle"
        default: "questionmark.circle"
        }
    }

    private var statusTitle: String {
        switch stream.paused {
        case true: String(localized: "stats.live.paused", defaultValue: "Paused")
        case false: String(localized: "stats.live.playing", defaultValue: "Playing")
        default: String(localized: "stats.value.unavailable", defaultValue: "Not reported")
        }
    }
}

struct StatisticsTrafficView: View {
    let streams: [StatisticsLiveStream]?
    var body: some View {
        VStack(spacing: 24) {
            StatisticsPanel(title: String(localized: "stats.traffic.history", defaultValue: "Traffic history"), symbol: "network") {
                StatisticsUnavailable(title: String(localized: "stats.traffic.notMeasured", defaultValue: "Bytes are not measured"),
                    message: String(localized: "stats.traffic.explanation", defaultValue:
                        "Jellyfin and Playback Reporting do not return transferred bytes per session. Total traffic, its trend and usage per user require a continuous server source. Missing data does not mean zero traffic."), symbol: "network.slash")
            }
            if let streams {
                let bitrates = streams.compactMap(\.bitrate)
                StatisticsPanel(title: String(localized: "stats.traffic.current", defaultValue: "Current reported bitrates"), symbol: "speedometer") {
                    StatisticsMetricGrid(metrics: [
                        .init(title: String(localized: "stats.traffic.known", defaultValue: "Streams with a reported bitrate"), value: "\(bitrates.count) / \(streams.count)", symbol: "play.rectangle"),
                        .init(title: String(localized: "stats.traffic.mean", defaultValue: "Mean in this snapshot"), value: StatisticsFormatting.bitrate(bitrates.isEmpty ? nil : Int(bitrates.reduce(Int64(0)) { $0 + Int64($1) } / Int64(bitrates.count))), symbol: "waveform.path"),
                        .init(title: String(localized: "stats.traffic.peak", defaultValue: "Maximum in this snapshot"), value: StatisticsFormatting.bitrate(bitrates.max()), symbol: "arrow.up.right")
                    ])
                    StatisticsNotice(text: String(localized: "stats.traffic.bitrateNote", defaultValue:
                        "Encoded source or transcode bitrate, when reported; not measured network speed or a historical peak. No byte estimate is made from the playback position."))
                }
            }
        }
    }
}

struct StatisticsDashboardTrafficView: View {
    let page: StatisticsDashboardPage<StatisticsDashboardTraffic>
    var personal = false
    var isLoading = false
    var userName: ((String) -> String)?
    var loadMore: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme

    private let measured = String(localized: "stats.traffic.measuredBytes", defaultValue: "Measured bytes")
    private let estimated = String(localized: "stats.traffic.estimatedBytes", defaultValue: "Jellyfin estimate")
    private let tracearr = String(localized: "stats.traffic.tracearrEstimatedBytes", defaultValue: "Tracearr estimate")
    private var data: StatisticsDashboardTraffic { page.data }
    private var showsMeasurement: Bool { data.meterEnabled || data.totals.measuredBytes != nil }
    private var showsTracearr: Bool { (data.totals.tracearrSessions ?? 0) > 0 }

    var body: some View {
        VStack(spacing: 24) {
            StatisticsPanel(title: personal ? String(localized: "stats.personal.traffic", defaultValue: "Your traffic")
                            : String(localized: "stats.traffic.history", defaultValue: "Traffic history"), symbol: "network", tint: .blue) {
                totals
                if showsMeasurement, let available = data.totals.eligibleRequests, let measured = data.totals.measuredRequests {
                    Text("stats.traffic.requestCoverage \(measured) \(available)")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let active = data.totals.activeStreamMs, active > 0 {
                    let covered = StatisticsFormatting.duration((data.totals.bitrateCoveredMs ?? 0) / 1000)
                    Text("stats.traffic.bitrateCoverage \(covered) \(StatisticsFormatting.duration(active / 1000))")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                StatisticsNotice(text: String(localized: "stats.traffic.dashboardNote", defaultValue:
                    "Jellyfin estimates use the reported bitrate during confirmed playback and work without a proxy."))
                if showsTracearr, let sessions = data.totals.tracearrSessions {
                    Text("stats.traffic.tracearrCoverage \(data.totals.tracearrSessionsWithEstimate ?? 0) \(sessions)")
                        .font(.footnote).foregroundStyle(.secondary)
                    StatisticsNotice(text: String(localized: "stats.traffic.tracearrNote", defaultValue:
                        "Tracearr estimates use the saved bitrate and duration. Each session is counted on its start date (UTC)."))
                }
            }
            if data.days.contains(where: { $0.estimatedBytes != nil || $0.tracearrEstimatedBytes != nil || $0.measuredBytes != nil }) {
                StatisticsPanel(title: page.bucket == .month
                                ? String(localized: "stats.traffic.monthly", defaultValue: "Traffic by month (UTC)")
                                : String(localized: "stats.traffic.daily", defaultValue: "Traffic by day (UTC)"),
                                symbol: "chart.bar.xaxis", tint: .blue) {
                    trend
                }
            }
            if let users = data.users, !users.isEmpty {
                StatisticsPanel(title: String(localized: "stats.traffic.byUser", defaultValue: "Traffic by user"), symbol: "person.2") {
                    ForEach(users) { user in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(user.name ?? user.userId.flatMap { userName?($0) }
                                ?? String(localized: "stats.user.unknown", defaultValue: "Unknown user")).font(.headline)
                            LabeledContent(estimated, value: StatisticsFormatting.bytes(user.estimatedBytes))
                            if showsTracearr {
                                LabeledContent(tracearr, value: StatisticsFormatting.bytes(user.tracearrEstimatedBytes))
                            }
                            if showsMeasurement {
                                LabeledContent(measured, value: StatisticsFormatting.bytes(user.measuredBytes))
                            }
                        }
                        .font(.subheadline)
                        .accessibilityElement(children: .combine)
                        Divider()
                    }
                    if data.nextUser != nil, let loadMore {
                        Button("stats.dashboard.moreUsers", action: loadMore)
                            .foregroundStyle(.primary).disabled(isLoading)
                    }
                }
            }
        }
    }

    private var totals: some View {
        let total = data.totals
        var metrics: [StatisticsMetric] = [
            .init(title: estimated, value: StatisticsFormatting.bytes(total.estimatedBytes), symbol: "waveform.path", tint: .amber)
        ]
        if showsTracearr {
            metrics.append(.init(title: tracearr, value: StatisticsFormatting.bytes(total.tracearrEstimatedBytes), symbol: "clock.arrow.circlepath", tint: .violet))
        }
        if showsMeasurement {
            metrics.append(.init(title: measured, value: StatisticsFormatting.bytes(total.measuredBytes), symbol: "arrow.down.to.line", tint: .blue))
        }
        metrics += [
            .init(title: String(localized: "stats.traffic.averageReported", defaultValue: "Average reported bitrate"),
                  value: StatisticsFormatting.bitrate(total.weightedAdvertisedBps.flatMap { Int(exactly: $0.rounded()) }),
                  symbol: "speedometer", tint: .mint),
            .init(title: String(localized: "stats.traffic.peakReported", defaultValue: "Highest reported bitrate"),
                  value: StatisticsFormatting.bitrate(total.peakAdvertisedBps), symbol: "arrow.up.right", tint: .pink)
        ]
        return StatisticsMetricGrid(metrics: metrics)
    }

    private var trend: some View {
        let marks: [(String, StatisticsTint, KeyPath<StatisticsTrafficSample, Int64?>)] = [
            (estimated, .amber, \.estimatedBytes),
            (tracearr, .violet, \.tracearrEstimatedBytes),
            (measured, .blue, \.measuredBytes)
        ]
        let visibleMarks = marks.filter { mark in data.days.contains { $0[keyPath: mark.2] != nil } }
        let dates: StatisticsChartDates = page.bucket == .month ? .month : .day
        return Chart {
            ForEach(data.days) { bucket in
                if let date = dates.parse(bucket.id) {
                    ForEach(visibleMarks, id: \.0) { mark in
                        if let bytes = bucket[keyPath: mark.2] { bar(date, dates: dates, bytes: bytes, kind: mark.0) }
                    }
                }
            }
        }
        .chartForegroundStyleScale(domain: visibleMarks.map(\.0), range: visibleMarks.map { $0.1.color(in: colorScheme) })
        .chartLegend(position: .bottom, alignment: .leading, spacing: 10)
        .statisticsChartXAxis(dates: dates, categories: data.days.map(\.id))
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { mark in
                AxisGridLine().foregroundStyle(.primary.opacity(0.12))
                AxisValueLabel {
                    if let value = mark.as(Double.self), let bytes = Int64(exactly: value.rounded()) {
                        Text(StatisticsFormatting.bytes(bytes))
                    }
                }
            }
        }
        .frame(height: 220)
    }

    private func bar(_ date: Date, dates: StatisticsChartDates, bytes: Int64, kind: String) -> some ChartContent {
        BarMark(x: .value(String(localized: "stats.chart.period", defaultValue: "Period"), date,
                          unit: dates.unit, calendar: dates.calendar),
                y: .value(String(localized: "stats.traffic.bytes", defaultValue: "Bytes"), Double(bytes)))
            .foregroundStyle(by: .value(String(localized: "stats.observed.sourcePicker", defaultValue: "Source"), kind))
            .position(by: .value(String(localized: "stats.observed.sourcePicker", defaultValue: "Source"), kind))
            .accessibilityLabel(dates.label(date) + " · " + kind)
            .accessibilityValue(StatisticsFormatting.bytes(bytes))
    }
}
