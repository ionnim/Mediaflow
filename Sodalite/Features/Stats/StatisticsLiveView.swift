import SwiftUI
import MapKit

struct StatisticsLiveView: View {
    let streams: [StatisticsLiveStream]?
    let updatedAt: Date?
    let stale: Bool

    var body: some View {
        if let streams {
            VStack(alignment: .leading, spacing: 24) {
                StatisticsMetricGrid(metrics: [
                    .init(title: String(localized: "stats.live.streams", defaultValue: "Active streams"), value: String(streams.count), symbol: "play.rectangle"),
                    .init(title: String(localized: "stats.live.playing", defaultValue: "Playing"), value: String(streams.filter { $0.paused == false }.count), symbol: "play.fill"),
                    .init(title: String(localized: "stats.live.paused", defaultValue: "Paused"), value: String(streams.filter { $0.paused == true }.count), symbol: "pause.fill"),
                    .init(title: "Direct Play", value: String(streams.filter { $0.method == .directPlay }.count), symbol: "checkmark.circle")
                ])
                HStack {
                    if let updatedAt {
                        Text("stats.live.updated \(updatedAt.formatted(date: .omitted, time: .standard))")
                    }
                    Spacer()
                    Text(stale ? "stats.live.stale" : "stats.live.refreshInterval")
                }
                .font(.footnote).foregroundStyle(.secondary)

                if streams.isEmpty {
                    StatisticsUnavailable(title: String(localized: "stats.live.empty", defaultValue: "No active streams"),
                        message: String(localized: "stats.live.emptyNote", defaultValue: "Jellyfin is not reporting any playing content on this server."), symbol: "tv")
                        .accessibilityIdentifier("statistics.live.empty")
                } else {
                    LazyVGrid(columns: [.init(.adaptive(minimum: cardWidth), alignment: .top)], spacing: 18) {
                        ForEach(streams) { stream in StatisticsStreamCard(stream: stream) }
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
    var body: some View {
        StatisticsPanel(title: stream.userName ?? String(localized: "stats.user.unknown", defaultValue: "Unknown user"), symbol: "person.crop.circle") {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(stream.title).font(.title3.bold()).fixedSize(horizontal: false, vertical: true)
                    if let subtitle = stream.subtitle { Text(subtitle).font(.subheadline).foregroundStyle(.secondary) }
                }
                HStack {
                    Label(statusTitle, systemImage: stream.paused == true ? "pause.circle" : "play.circle")
                    Spacer()
                    Text(stream.method.title).font(.caption.weight(.medium))
                }
                .font(.subheadline)
                if let progress = stream.progress {
                    ProgressView(value: progress).tint(.accentColor)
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
