import SwiftUI
import Combine
import AetherEngine

/// Engine diagnostics shown by the transport's info button, either on the picture or in the detailed panel.
///
/// Data is split for honesty, and the split runs the other way from what a media app usually does. The
/// ENGINE is asked first for everything it observes (codec, dimensions, frame rate, dynamic range, decoders,
/// audio tracks, telemetry): it describes the stream that actually arrived, and it answers on a live channel
/// and on a slim episode payload alike. JELLYFIN answers only the three things the engine structurally
/// cannot know, because it is handed `/Videos/{id}/stream.mkv?api_key=...` and never sees them: the
/// server-side filename, the file size, and the subtitle titles of tracks the server delivers separately.
///
/// The media description arrives as `PlaybackSourceFacts`, resolved once in the view model so this panel and
/// the section cursor that pages through it cannot disagree about which sections exist.
struct StatsOverlayView: View {
    @ObservedObject var player: AetherEngine
    /// Timer-sampled telemetry observed separately since the engine.diagnostics split (engine's objectWillChange no longer fires on 1 Hz samples). Mounted only while the panel is open, scoping the 1 Hz re-render to this view.
    @ObservedObject var diagnostics: EngineDiagnostics
    private let viewModel: PlayerViewModel
    private let videoArea: CGRect?
    private let playerInsets: EdgeInsets
    @Environment(\.locale) private var locale
    @State private var sourceRate = SourceRate()
    /// Container metadata for the version actually playing, session source first, launch item second.
    let facts: PlaybackSourceFacts
    /// Active subtitle stream's container index (matches `MediaStream.index`), or `nil` when off.
    let activeSubtitleIndex: Int?
    /// Cursor into `PlayerViewModel.statsSectionAnchors`, written by PlayerView's press handlers to drive the ScrollViewReader to the Up/Down-navigated section.
    let scrollSectionIndex: Int
    /// The sections that have something to say, from `PlayerViewModel.statsSectionAvailability`. Rendering
    /// and cursor paging read the same set, so Up/Down can never land on an anchor that was not drawn.
    let availableSections: Set<Int>
    /// Live session: the channel section takes the file section's place, because a tuner has no file.
    let isLiveSession: Bool
    let liveChannel: JellyfinChannel?
    let liveRoute: PlayerViewModel.LiveRoute?
    /// Jellyfin's handle for the open tuner, which is what a server-side log is correlated against.
    let liveStreamID: String?
    /// How Jellyfin is delivering a VOD session (direct play, direct stream, transcode). Live says the same
    /// thing with its route instead.
    let playMethod: PlayMethod?

    init(viewModel: PlayerViewModel, videoArea: CGRect? = nil, playerInsets: EdgeInsets = .init()) {
        self.viewModel = viewModel
        self.videoArea = videoArea
        self.playerInsets = playerInsets
        self.player = viewModel.player
        self.diagnostics = viewModel.player.diagnostics
        self.facts = viewModel.statsSourceFacts
        self.activeSubtitleIndex = viewModel.activeSubtitleIndex
        self.scrollSectionIndex = viewModel.statsSectionIndex
        self.availableSections = viewModel.statsSectionAvailability
        self.isLiveSession = viewModel.isLiveSession
        self.liveChannel = viewModel.liveChannel
        self.liveRoute = viewModel.liveRoute
        self.liveStreamID = viewModel.activeLiveStreamID
        self.playMethod = viewModel.activePlayMethod
    }

    private var isCompact: Bool { viewModel.preferences.engineDiagnosticsMode == .nerds }

    private var panelWidth: CGFloat {
        #if os(iOS) || os(macOS)
        return 380
        #else
        return 560
        #endif
    }

    private var videoStream: MediaStream? {
        facts.stream(ofType: .video)
    }

    /// Jellyfin's video stream where it describes what plays, nil under a transcode (upstream #87).
    private var fileVideoStream: MediaStream? {
        Self.fileFactsDescribePlayback(playMethod: playMethod) ? videoStream : nil
    }

    /// Whether the library file's own facts describe the video on screen. Under a transcode they describe
    /// the file the server re-encodes, not the stream that arrives.
    static func fileFactsDescribePlayback(playMethod: PlayMethod?) -> Bool {
        playMethod != .transcode
    }

    private var activeAudioStream: MediaStream? {
        facts.stream(ofType: .audio, index: player.activeAudioTrackIndex)
    }

    private var activeEngineAudioTrack: TrackInfo? {
        player.audioTracks.first { $0.id == player.activeAudioTrackIndex }
    }

    private var activeSubtitleStream: MediaStream? {
        facts.stream(ofType: .subtitle, index: activeSubtitleIndex)
    }

    var body: some View {
        GeometryReader { geo in
            #if os(iOS)
            let allotted = CGRect(origin: .zero, size: geo.size)
            let (screen, insets) = (geo.size, playerInsets)
            #else
            let allotted = geo.frame(in: .global)
            let (screen, insets) = Self.hostGeometry(fallback: geo.size)
            #endif
            if isCompact {
                compactOverlay(screen: screen, insets: insets, allotted: allotted)
            } else {
                HStack(spacing: 0) {
                    Spacer()
                    panel
                        #if os(iOS) || os(macOS)
                        .padding(.trailing, 16)
                        .padding(.vertical, 16)
                        #else
                        .padding(.trailing, 40)
                        .padding(.vertical, 40)
                        #endif
                }
                .padding(insets)
                .frame(width: screen.width, height: screen.height)
                .position(x: screen.width / 2 - allotted.minX, y: screen.height / 2 - allotted.minY)
            }
        }
        .allowsHitTesting(!isCompact)
        // The first published value on subscription may predate the overlay. Time only fresh samples.
        .onReceive(diagnostics.$liveTelemetry.dropFirst()) { telemetry in
            sourceRate.sample(bytes: telemetry?.demuxerBytesFetched, at: ProcessInfo.processInfo.systemUptime)
        }
        .transition(isCompact ? .opacity : .move(edge: .trailing).combined(with: .opacity))
    }

    #if !os(iOS)
    private static func hostGeometry(fallback: CGSize) -> (CGSize, EdgeInsets) {
        #if os(macOS)
        // The Mac mounts the panel straight over the window's content, which has no insets to undo.
        return (fallback, EdgeInsets())
        #else
        let size = UIApplication.shared.connectedScenes
            .lazy.compactMap { $0 as? UIWindowScene }
            .first?.screen.bounds.size ?? CGSize(width: 1920, height: 1080)
        return (size, EdgeInsets())
        #endif
    }
    #endif

    /// Latches once the slide-in settles, gating scrollTo so the mount-time `statsSectionIndex = 0` reset (fires the same render cycle) doesn't run a 0.2s scrollTo that fights the panel's 0.25s `.move(edge: .trailing)` transition (stuck-halfway-in for ~1s).
    @State private var didFinishAppearTransition = false
    @StateObject private var refreshMonitor = DisplayRefreshMonitor()

    @ViewBuilder
    private func compactOverlay(screen: CGSize, insets: EdgeInsets, allotted: CGRect) -> some View {
        // Share the picture geometry with subtitles, including aspect-fit, fill and anamorphic video.
        let area = videoArea ?? CGRect(origin: .zero, size: screen)
        let safe = CGRect(x: insets.leading, y: insets.top,
                          width: max(0, screen.width - insets.leading - insets.trailing),
                          height: max(0, screen.height - insets.top - insets.bottom))
        let picture = SubtitleOverlayView.videoRect(videoSize: viewModel.videoSize, in: area.size,
                                                     fillsSurface: viewModel.pictureMode == .fill)
            .offsetBy(dx: area.minX, dy: area.minY).intersection(area).intersection(safe)
        if !picture.isEmpty {
            let rows = compactRows
            ViewThatFits(in: .vertical) {
                compactTable(rows[...])
                HStack(alignment: .top, spacing: 16) {
                    compactTable(rows.prefix(5))
                    compactTable(rows.dropFirst(5))
                }
            }
            #if os(tvOS)
            .font(.system(size: 23, weight: .semibold))
            .padding(.horizontal, 40)
            #else
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 12)
            #endif
            .padding(.vertical, 6)
            .monospacedDigit()
            .foregroundStyle(.white)
            .shadow(color: .black, radius: 1)
            .shadow(color: .black, radius: 2, y: 1)
            .frame(width: picture.width, height: picture.height, alignment: .trailing)
            .position(x: picture.midX - allotted.minX, y: picture.midY - allotted.minY)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("player.stats.compact")
        }
    }

    private typealias CompactStat = (label: LocalizedStringKey, value: String)

    private var compactRows: [CompactStat] {
        let telemetry = diagnostics.liveTelemetry
        let audioTrack = activeEngineAudioTrack
        let fileAudio = Self.fileFactsDescribePlayback(playMethod: playMethod) ? activeAudioStream : nil
        let channels = audioTrack?.channels ?? fileAudio?.channels ?? 0
        let bitrate = telemetry?.instantBitrateMbps ?? telemetry?.averageBitrateMbps
            ?? videoBitrate.map { Double($0) / 1_000_000 }
        return [
            ("player.stats.bitrate", Self.formatRate(bitrate, locale: locale)),
            ("player.stats.buffer", Self.formatCompactBuffer(bufferAhead, locale: locale)),
            ("player.stats.network", Self.formatRate(network.mbps, locale: locale)),
            ("player.stats.compact.droppedFrames", telemetry?.droppedFrameCount.map(String.init) ?? "—"),
            ("detail.tech.codec", player.sourceVideoCodecName?.uppercased() ?? fileVideoStream?.codec?.uppercased() ?? "—"),
            ("detail.tech.resolution", resolutionLabel ?? "—"),
            ("player.stats.dynamicRange", player.sourceVideoWidth > 0 ? videoRangeLabel : "—"),
            ("player.stats.compact.audioCodec", audioTrack?.codec.uppercased() ?? fileAudio?.codec?.uppercased() ?? "—"),
            ("detail.tech.channels", channels > 0 ? Self.channelLayoutLabel(channels) : "—"),
        ]
    }

    private func compactTable(_ rows: ArraySlice<CompactStat>) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 3) {
            ForEach(rows.indices, id: \.self) { index in
                GridRow {
                    Text(rows[index].label)
                    Text(verbatim: rows[index].value)
                        .gridColumnAlignment(.trailing)
                }
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    static func formatRate(_ mbps: Double?, locale: Locale) -> String {
        guard let mbps, mbps.isFinite, mbps >= 0 else { return "—" }
        if mbps > 0, mbps < 0.05 { return "<" + 0.1.formatted(.number.locale(locale)) + " Mbps" }
        return mbps.formatted(.number.precision(.fractionLength(1)).locale(locale)) + " Mbps"
    }

    private var bufferAhead: Double? {
        Self.bufferAhead(route: player.videoRoute, isLive: isLiveSession,
                         nativeSeconds: diagnostics.liveTelemetry?.forwardBufferSeconds,
                         playhead: player.currentTime, bufferedPosition: player.bufferedPosition)
    }

    // The transport uses this same frontier. On loopback it includes contiguous disk segments.
    // On remote HLS the engine already selects the loaded range touching the playhead.
    static func bufferAhead(route: VideoRoute, isLive: Bool, nativeSeconds: Double?,
                            playhead: Double, bufferedPosition: Double) -> Double? {
        guard route != .none, route != .audio else { return nil }
        let seconds = isLive && route != .software ? nativeSeconds : bufferedPosition - playhead
        guard let seconds, seconds.isFinite else { return nil }
        return max(0, seconds)
    }

    static func cachedBehind(playhead: Double, ranges: [ClosedRange<Double>]) -> Double? {
        guard playhead.isFinite, let span = ranges.first(where: { $0.contains(playhead) }),
              span.lowerBound.isFinite else { return nil }
        return playhead - span.lowerBound
    }

    /// Bytes delivered to the playback reader over the actual interval between engine ticks.
    /// Even identical snapshots are significant on pause. A new load publishes nil.
    struct SourceRate {
        private var previous: (bytes: Int64, time: TimeInterval)?
        private(set) var mbps: Double?

        mutating func sample(bytes: Int64?, at time: TimeInterval) {
            mbps = nil
            guard let bytes, bytes >= 0, time.isFinite else { previous = nil; return }
            defer { previous = (bytes, time) }
            guard let previous, bytes >= previous.bytes, time > previous.time else { return }
            mbps = Double(bytes - previous.bytes) * 8 / (time - previous.time) / 1_000_000
        }
    }

    private var network: (mbps: Double?, transferred: Int64?) {
        let telemetry = diagnostics.liveTelemetry
        return Self.network(route: player.videoRoute, local: viewModel.isLocalSession,
                            sourceMbps: sourceRate.mbps, sourceBytes: telemetry?.demuxerBytesFetched,
                            playerMbps: telemetry?.networkThroughputMbps, playerBytes: telemetry?.networkTransferredBytes)
    }

    // On loopback AVPlayer's access log measures local HTTP traffic, including cache hits.
    static func network(route: VideoRoute, local: Bool, sourceMbps: Double?, sourceBytes: Int64?,
                        playerMbps: Double?, playerBytes: Int64?) -> (mbps: Double?, transferred: Int64?) {
        guard !local else { return (nil, nil) }
        switch route {
        case .loopback, .software: return (sourceBytes == nil ? nil : sourceMbps, sourceBytes)
        case .remoteBypass: return (playerMbps, playerBytes)
        case .audio, .none: return (nil, nil)
        }
    }

    static func formatCompactBuffer(_ seconds: Double?, locale: Locale) -> String {
        guard let seconds else { return "—" }
        return Measurement(value: seconds, unit: UnitDuration.seconds).formatted(
            .measurement(width: .abbreviated, usage: .asProvided,
                         numberFormatStyle: .number.precision(.fractionLength(1))).locale(locale)
        )
    }

    private var panel: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    #if os(iOS) || os(macOS)
                    HStack {
                        Text("settings.playback.engineDiagnostics.title")
                            .font(.title3)
                            .fontWeight(.bold)
                            .foregroundStyle(.white)
                        Spacer()
                        Button { viewModel.showStatsOverlay = false } label: {
                            Image(systemName: "xmark")
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(8)
                                .background(.ultraThinMaterial, in: Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("common.close"))
                    }
                    #else
                    Text("settings.playback.engineDiagnostics.title")
                        .font(.title3)
                        .fontWeight(.bold)
                        .foregroundStyle(.white)
                    #endif

                    anchored(StatsSection.live) { liveSection }
                    anchored(StatsSection.playback) { playbackSection }
                    #if os(iOS)
                    if !isLiveSession, PlaybackHaptics.isSupported, viewModel.preferences.device.playbackHapticsEnabled {
                        hapticTimingSection
                    }
                    #endif
                    anchored(StatsSection.video) { videoSection }
                    anchored(StatsSection.audio) { audioSection }
                    anchored(StatsSection.subtitle) { subtitleSection }
                    // One index, two contents: a live session has a channel where a file would be.
                    anchored(StatsSection.source) {
                        if isLiveSession { channelSection } else { fileSection }
                    }
                    anchored(StatsSection.engine) { engineSection }
                    anchored(StatsSection.buffer) { bufferSection }
                    anchored(StatsSection.network) { networkSection }
                }
                .padding(28)
                .frame(width: panelWidth, alignment: .topLeading)
            }
            .onChange(of: scrollSectionIndex) { _, newIndex in
                // Skip auto-scroll while sliding in (the mount-time index-0 reset fires here and the two animations conflict); content starts at top anyway.
                guard didFinishAppearTransition else { return }
                let anchors = PlayerViewModel.statsSectionAnchors
                guard anchors.indices.contains(newIndex) else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    // `.top` keeps the active section header at the top edge, mirroring transport-bar dropdowns.
                    proxy.scrollTo(anchors[newIndex], anchor: .top)
                }
            }
        }
        .frame(maxHeight: .infinity)
        .frame(width: panelWidth)
        .background(.ultraThinMaterial)
        .environment(\.colorScheme, .dark)
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(Color.Theme.panelEdge, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.4), radius: 18, y: 6)
        .task {
            // Wait past the 0.25s entrance transition (+ buffer) before unlatching the scrollTo gate.
            try? await Task.sleep(for: .milliseconds(300))
            didFinishAppearTransition = true
        }
        // The display link ticks at the panel's rate, so it runs only while the panel is open.
        .onAppear { refreshMonitor.start() }
        .onDisappear { refreshMonitor.stop() }
        .accessibilityIdentifier("player.stats.developers")
    }

    #if os(iOS)
    private var hapticTimingSection: some View {
        section("player.haptics.timing.title") {
            if case .sampling = viewModel.playbackHapticTimingStatus {
                ProgressView("player.haptics.timing.sampling")
                    .font(.caption)
            } else {
                Button {
                    viewModel.beginPlaybackHapticTimingMeasurement()
                } label: {
                    Label("player.haptics.timing.start", systemImage: PlaybackHaptics.symbol)
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("player.haptics.timing.start")
            }
            switch viewModel.playbackHapticTimingStatus {
            case .idle, .sampling:
                Text("player.haptics.timing.still")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .interrupted, .unavailable:
                Text("player.haptics.timing.resume")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .finished(let report):
                row("player.haptics.timing.analysis", value: hapticMilliseconds(report.analysisLead))
                row("player.haptics.timing.command", value: hapticMilliseconds(report.schedulingOffset))
                row("player.haptics.timing.motor", value: hapticMilliseconds(report.motorOffset))
                row("player.haptics.timing.samples", value: "\(report.measuredCount) / \(report.scheduledCount)")
                Text(LocalizedStringKey(report.measuredCount > 0 ? "player.haptics.timing.log" : "player.haptics.timing.noMotion"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func hapticMilliseconds(_ seconds: Double?) -> String {
        guard let seconds else { return "—" }
        return Measurement(value: seconds * 1_000, unit: UnitDuration.milliseconds).formatted(
            .measurement(width: .abbreviated, usage: .asProvided,
                         numberFormatStyle: .number.sign(strategy: .always()).precision(.fractionLength(0))).locale(locale)
        )
    }
    #endif

    /// Draws a section only when the shared availability set lists it, under the anchor and highlight the
    /// cursor uses. Going through one helper is what keeps "rendered" and "reachable by Up/Down" the same
    /// list; they were two lists, computed in two files, and they had already drifted.
    @ViewBuilder
    private func anchored<C: View>(_ index: Int, @ViewBuilder _ content: () -> C) -> some View {
        if availableSections.contains(index) {
            content()
                .id(PlayerViewModel.statsSectionAnchors[index])
                .modifier(StatsSectionHighlight(isCurrent: scrollSectionIndex == index))
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var liveSection: some View {
        section("player.stats.section.live") {
            let telemetry = diagnostics.liveTelemetry
            row(
                "player.stats.bitrate",
                value: Self.formatBitratePair(
                    instant: telemetry?.instantBitrateMbps,
                    average: telemetry?.averageBitrateMbps, locale: locale
                )
            )
            if bufferAhead != nil || telemetry?.cachedBytes != nil {
                row(
                    "player.stats.buffer",
                    value: Self.formatBufferPair(
                        seconds: bufferAhead, cachedBytes: telemetry?.cachedBytes, locale: locale
                    )
                )
            }
            // Decoded video queued past the clock. Sub-second on a healthy software session: the
            // demux loop reads on renderer back-pressure, so this is a cushion, not a buffer.
            if let cushion = telemetry?.displayCushionSeconds {
                row("player.stats.decodeCushion", value: String(format: "%.2f s", cushion))
            }
            // Fetched but not yet demuxed: the runway that does exist ahead of the read cursor.
            if let ahead = telemetry?.readerWindowAheadBytes {
                row("player.stats.readerAhead", value: Self.formatByteCount(Int64(ahead), locale: locale))
            }
            if !viewModel.isLocalSession {
                let transfer = network
                row("player.stats.network", value: Self.formatNetworkPair(
                    mbps: transfer.mbps, transferred: transfer.transferred, locale: locale))
                let hint: LocalizedStringKey = player.videoRoute == .remoteBypass
                    ? "player.stats.network.hlsHint" : "player.stats.network.sourceHint"
                Text(hint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let dropped = telemetry?.droppedFrameCount {
                row("player.stats.droppedFrames", value: "\(dropped)")
            }
            if let delay = telemetry?.accumulatedFrameDelaySeconds {
                row("player.stats.frameDelay", value: String(format: "%.2f s", delay))
            }
            if let fps = telemetry?.observedFps {
                row("player.stats.fpsObserved", value: String(format: "%.2f fps", fps))
            }
            if let gap = telemetry?.avSyncGapMs {
                row(
                    "player.stats.avGap",
                    value: Self.formatAVGap(gap),
                    valueColor: Self.avGapColor(gap)
                )
            }
        }
    }

    private var playbackSection: some View {
        section("player.stats.section.playback") {
            row("player.stats.backend", value: backendLabel)
            if !isLiveSession, player.videoRoute != .none {
                row("player.stats.route", value: player.videoRoute.rawValue)
            }
            if let decoder = player.activeVideoDecoder {
                row("player.stats.videoDecoder", value: decoder)
            }
            if let decoder = player.activeAudioDecoder {
                row("player.stats.audioDecoder", value: decoder)
            }
            // Jellyfin's own vocabulary, untranslated on purpose: this is the value a server log and a
            // Jellyfin dashboard session both spell "DirectPlay", and a translated one cannot be matched
            // against either. Live omits it, its route says the same thing more precisely.
            if !isLiveSession, let playMethod {
                row("player.stats.playMethod", value: playMethod.rawValue)
            }
            // What libavformat OPENED, which under a transcode is not what the library holds. The file
            // section below still names the library's container, and the two differing is the point.
            if let container = player.sourceContainerFormat {
                row("player.stats.container", value: container)
            }
        }
    }

    /// Engine first on every row. It reads the stream that arrived, so it answers for a live channel and for
    /// an episode whose Jellyfin payload carries no streams at all; the container stream fills in the codec
    /// profile, which the engine does not publish, and stands in before the probe lands.
    private var videoSection: some View {
        section("detail.tech.video") {
            if let codec = videoCodecLabel {
                row("detail.tech.codec", value: codec)
            }
            if let resolution = resolutionLabel {
                row("detail.tech.resolution", value: resolution)
            }
            if let fps = player.sourceVideoFrameRate
                ?? fileVideoStream?.realFrameRate ?? fileVideoStream?.averageFrameRate {
                row("detail.tech.framerate", value: FrameRateFormat.fps(fps))
            }
            // Next to the frame rate on purpose: 23.976 fps over 23.976 Hz is a match, over 24 or 60 Hz it is not.
            if let hz = refreshMonitor.refreshRate {
                row("player.stats.displayRefresh", value: FrameRateFormat.hz(hz))
            }
            if let deinterlace = player.decodedVideoFormat?.deinterlace {
                row("player.stats.deinterlacing", value: Self.deinterlaceLabel(
                    deinterlace, sourceFrameRate: player.sourceVideoFrameRate))
            }
            if let bps = videoBitrate {
                row("detail.tech.bitrate", value: Self.formatBitrate(bps))
            }
            row("player.stats.dynamicRange", value: videoRangeLabel)
            if let format = videoStreamFormat {
                if let pixelFormat = format.pixelFormat {
                    row("player.stats.pixelFormat", value: pixelFormat)
                }
                if let depth = format.bitDepth {
                    row("player.stats.bitDepth", value: "\(depth)-bit")
                }
                if let primaries = format.colorPrimariesLabel {
                    row("player.stats.colorPrimaries", value: primaries)
                }
                if let transfer = format.transferLabel {
                    row("player.stats.colorTransfer", value: transfer)
                }
                if let matrix = format.matrixLabel {
                    row("player.stats.colorMatrix", value: matrix)
                }
                if let range = format.rangeLabel {
                    row("player.stats.colorRange", value: range)
                }
            }
            if let decoded = player.decodedVideoFormat {
                row("player.stats.displayBuffer", value: decoded.pixelBufferLabel)
            }
            if let upscale = player.activeUpscale {
                row("player.stats.upscaling", value: Self.upscaleLabel(
                    sourceSize: upscale.sourceSize, mlScale: upscale.mlScale, targetSize: upscale.targetSize,
                    degraded: upscale.degraded, disabledReason: upscale.disabledReason,
                    lineArt: upscale.scaler == .lineArt, lanczos: upscale.scaler == .lanczos,
                    ewa: upscale.ewaLanczos != nil))
            }
        }
    }

    /// AE#658: what the engine's own decoder produced where it decodes (software path), the source's
    /// declaration otherwise. On the native path AVPlayer decodes and the frames never reach the engine.
    private var videoStreamFormat: VideoStreamFormat? {
        player.decodedVideoFormat?.frame ?? player.sourceVideoStreamFormat
    }

    /// Prefer the engine's TrackInfo (live Atmos flag + channel count); the Jellyfin MediaStream fills the
    /// bitrate and the friendlier language title, and stands in during the session-start window before the
    /// engine has resolved a track.
    private var audioSection: some View {
        let engineTrack = activeEngineAudioTrack
        return section("detail.tech.audio") {
            if let codec = engineTrack?.codec.uppercased()
                ?? activeAudioStream?.codec?.uppercased() {
                row("detail.tech.codec", value: engineTrack?.profile.map { "\(codec) · \($0)" } ?? codec)
            }
            let channels = engineTrack?.channels ?? activeAudioStream?.channels ?? 0
            let isAtmos = engineTrack?.isAtmos ?? false
            if channels > 0 {
                row(
                    "detail.tech.channels",
                    value: isAtmos
                        ? "\(Self.channelLayoutLabel(channels)) · Atmos"
                        : Self.channelLayoutLabel(channels)
                )
            }
            if let rate = engineTrack?.sampleRate, rate > 0 {
                row("player.stats.sampleRate", value: Self.formatSampleRate(rate))
            }
            if let bits = engineTrack?.bitsPerSample, bits > 0 {
                row("player.stats.bitDepth", value: "\(bits)-bit")
            }
            if let sampleFormat = engineTrack?.sampleFormat {
                row("player.stats.sampleFormat", value: sampleFormat)
            }
            let bitrate = activeAudioStream?.bitRate.map(Int64.init)
                ?? engineTrack.map(\.bitrate)
            if let bitrate, bitrate > 0 {
                row("detail.tech.bitrate", value: Self.formatBitrate(Int(bitrate)))
            }
            if let lang = activeAudioStream?.displayTitle
                ?? engineTrack?.language
                ?? activeAudioStream?.language {
                row("detail.tech.language", value: lang)
            }
        }
    }

    /// The engine's track stands in where Jellyfin has no stream to name: a live channel carries its
    /// subtitles inside the transport stream, and the item that launched it is a channel, not a file.
    private var subtitleSection: some View {
        // A VOD track Jellyfin does not list carries its engine id inside its index (upstream #247).
        let engineID = activeSubtitleIndex.map { EngineSubtitleInventory.engineTrackID(forMenuIndex: $0) ?? $0 }
        let engineTrack = player.subtitleTracks.first { $0.id == engineID }
        return section("detail.tech.subtitles") {
            if let codec = activeSubtitleStream?.codec?.uppercased()
                ?? engineTrack?.codec.uppercased() {
                row("detail.tech.codec", value: codec)
            }
            if let lang = activeSubtitleStream?.displayTitle
                ?? activeSubtitleStream?.language
                ?? engineTrack?.language
                ?? engineTrack?.name {
                row("detail.tech.language", value: lang)
            }
            if activeSubtitleStream?.isForced == true || engineTrack?.isForced == true {
                row("player.stats.forced", value: "✓")
            }
        }
    }

    /// The one section Jellyfin owns outright. The engine is handed `/Videos/{id}/stream.mkv?api_key=...`
    /// and never learns the library path behind it, so filename and size can come from nowhere else.
    private var fileSection: some View {
        section("detail.tech.file") {
            if let container = facts.container?.uppercased() {
                row("detail.tech.format", value: container)
            }
            if let size = facts.sizeBytes {
                row("detail.tech.size", value: Self.formatByteCount(size, locale: locale))
            }
            if let filename = facts.fileName {
                row("detail.tech.filename", value: filename)
            }
        }
    }

    /// Live's answer to the file section. The route is the row that earns it: it decides whether Jellyfin is
    /// in the data path at all, it is the difference between one ffmpeg and two on the server, and until now
    /// it existed only as a `LogTap` line inside a diagnostic build's HUD, which is somewhere a reporter
    /// cannot reach. Here it is part of a screenshot (upstream #70, where the route was the missing witness).
    private var channelSection: some View {
        section("player.stats.section.channel") {
            if let name = liveChannel?.name, !name.isEmpty {
                row("player.stats.channelName", value: name)
            }
            if let number = liveChannel?.channelNumber, !number.isEmpty {
                row("player.stats.channelNumber", value: number)
            }
            if let liveRoute {
                // Untranslated, like the play method: the value's whole job is to match the `route=` token
                // in the log a report is correlated against.
                row("player.stats.route", value: liveRoute.rawValue)
            }
            if let liveStreamID, !liveStreamID.isEmpty {
                row("player.stats.tuner", value: liveStreamID)
            }
        }
    }

    @ViewBuilder
    private var engineSection: some View {
        if let telemetry = diagnostics.liveTelemetry {
            section("player.stats.section.engine") {
                row("player.stats.producerRestarts", value: "\(telemetry.producerRestartCount)")
                row("player.stats.rss", value: "\(telemetry.rssMb) MB")
            }
        }
    }

    @ViewBuilder
    private var bufferSection: some View {
        if let telemetry = diagnostics.liveTelemetry {
            section("player.stats.section.buffer") {
                if player.videoRoute == .loopback, let seconds = telemetry.forwardBufferSeconds {
                    row("player.stats.avPlayerAhead", value: Self.formatCompactBuffer(seconds, locale: locale))
                }
                if let seconds = Self.cachedBehind(playhead: player.currentTime, ranges: player.residentRanges) {
                    row("player.stats.cachedBehind", value: Self.formatCompactBuffer(seconds, locale: locale))
                }
                let cache = diagnostics.sessionCacheStatus
                if cache.capability == .active {
                    row("player.stats.cacheBudget", value: Self.formatByteCount(Int64(cache.effectiveBudgetBytes), locale: locale))
                }
                row(
                    "player.stats.demuxerBytes",
                    value: Self.formatByteCount(telemetry.demuxerBytesFetched, locale: locale)
                )
                row(
                    "player.stats.muxedBytes",
                    value: Self.formatByteCount(telemetry.muxedBytesLifetime, locale: locale)
                )
                row(
                    "player.stats.audioBridge",
                    value: Self.formatByteCount(Int64(telemetry.audioBridgeLiveBytes), locale: locale)
                )
            }
        }
    }

    @ViewBuilder
    private var networkSection: some View {
        if let telemetry = diagnostics.liveTelemetry {
            section("player.stats.section.network") {
                if player.videoRoute == .loopback {
                    row("player.stats.localTransfer", value: Self.formatNetworkPair(
                        mbps: telemetry.networkThroughputMbps, transferred: telemetry.networkTransferredBytes, locale: locale))
                }
                row(
                    "player.stats.serverSent",
                    value: Self.formatByteCount(telemetry.serverBytesSentLifetime, locale: locale)
                )
                row(
                    "player.stats.serverRequests",
                    value: "\(telemetry.serverRequestCount)"
                )
            }
        }
    }

    // MARK: - Row + Section primitives

    private func section<C: View>(
        _ titleKey: LocalizedStringKey,
        @ViewBuilder _ content: () -> C
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(titleKey)
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.tint)
                .textCase(.uppercase)
                .padding(.bottom, 2)
            content()
        }
    }

    private func row(_ labelKey: LocalizedStringKey, value: String) -> some View {
        row(labelKey, value: value, valueColor: .white)
    }

    /// `row(_:value:)` with a caller-tinted value column (used by the live A/V-gap row for green/yellow/red); label column stays uncoloured for cross-locale legibility.
    private func row(
        _ labelKey: LocalizedStringKey,
        value: String,
        valueColor: Color
    ) -> some View {
        // 180pt label column fits the longer German/Romance terms ("Dynamikbereich", "Décodeur vidéo") on one line, trading slight English looseness for no mid-word truncation in the other 25 locales.
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(labelKey)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.55))
                .frame(width: 180, alignment: .leading)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Text(value)
                .font(.caption)
                .foregroundStyle(valueColor)
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Derived video labels

    private var videoCodecLabel: String? {
        Self.videoCodecLabel(engineName: player.sourceVideoCodecName,
                             engineProfile: player.sourceVideoStreamFormat?.profile,
                             file: fileVideoStream)
    }

    /// Engine spelling ("HEVC") with the profile appended when one is known, the engine's first. The file's
    /// codec and profile stand in only until the engine has probed, and never under a transcode.
    static func videoCodecLabel(engineName: String?, engineProfile: String?, file: MediaStream?) -> String? {
        guard let name = engineName?.uppercased() ?? file?.codec?.uppercased() else { return nil }
        let profile = engineProfile ?? file?.profile ?? ""
        return profile.isEmpty ? name : "\(name) \(profile)"
    }

    /// AetherEngine#846: the stage chain, source to delivered size. SD runs the VideoToolbox ML pass, then
    /// Lanczos the rest of the way unless the ML output already is the target. The engine stopped using
    /// MetalFX there, and a stage that dropped its ML pass reports itself as Lanczos.
    /// AetherEngine#1039: the line-art scaler restores, then upscales 2x, then resamples bilinearly where 2x
    /// misses. A degraded line-art stage has dropped the restore pass. Lanczos is one pass to the target.
    static func upscaleLabel(
        sourceSize: CGSize, mlScale: Float?, targetSize: CGSize, degraded: Bool, disabledReason: String?,
        lineArt: Bool = false, lanczos: Bool = false, ewa: Bool = false
    ) -> String {
        if let disabledReason { return "off (\(disabledReason))" }
        func size(_ s: CGSize) -> String { "\(Int(s.width.rounded()))×\(Int(s.height.rounded()))" }
        var steps = [size(sourceSize)]
        if lanczos {
            // degraded on a Lanczos plan means a heavier stage gave way to it: EWA, line art or the ML pass.
            let scaler = ewa ? "EWA Lanczos" : degraded ? "Lanczos (fallback)" : "Lanczos"
            return (steps + [scaler, size(targetSize)]).joined(separator: " → ")
        }
        if lineArt {
            if !degraded { steps.append("Restore") }
            steps.append("Line Art 2x")
            let landsOnTarget = abs(sourceSize.width * 2 - targetSize.width) <= 1
                && abs(sourceSize.height * 2 - targetSize.height) <= 1
            if !landsOnTarget { steps.append("Bilinear") }
            steps.append(size(targetSize))
            return steps.joined(separator: " → ")
        }
        var reached = sourceSize
        if let mlScale {
            steps.append("ML \(String(format: "%g", Double(mlScale)))x")
            reached = CGSize(width: sourceSize.width * CGFloat(mlScale), height: sourceSize.height * CGFloat(mlScale))
        }
        let landsOnTarget = abs(reached.width - targetSize.width) <= 1 && abs(reached.height - targetSize.height) <= 1
        if !landsOnTarget { steps.append("Lanczos") }
        steps.append(size(targetSize))
        return steps.joined(separator: " → ")
    }

    private var resolutionLabel: String? {
        Self.resolutionLabel(engineWidth: Int(player.sourceVideoWidth),
                             engineHeight: Int(player.sourceVideoHeight),
                             file: fileVideoStream,
                             scan: player.sourceVideoScan)
    }

    /// AE#983: the engine's scan verdict rides on the height ("1920×1080i · TFF"), nothing when it is unknown.
    static func resolutionLabel(
        engineWidth: Int, engineHeight: Int, file: MediaStream?, scan: VideoScan = .unknown
    ) -> String? {
        let size: String
        if engineWidth > 0, engineHeight > 0 {
            size = "\(engineWidth)×\(engineHeight)"
        } else if let w = file?.width, let h = file?.height {
            size = "\(w)×\(h)"
        } else {
            return nil
        }
        switch scan {
        case .unknown: return size
        case .progressive: return size + "p"
        case .interlaced(.topFieldFirst): return size + "i · TFF"
        case .interlaced(.bottomFieldFirst): return size + "i · BFF"
        case .interlaced(.unknown): return size + "i"
        }
    }

    /// "bwdif (CPU) → 25 fps": the filter, where it runs, and the rate it hands the display. Inverse
    /// telecine (AE#853) leads with "IVTC (GPU) +", and its output is film at 4/5 of the source rate.
    /// It runs on the CPU ahead of a GPU deinterlacer when the engine falls back (AE#1108).
    static func deinterlaceLabel(_ deinterlace: VideoDeinterlace, sourceFrameRate: Double?) -> String {
        let ivtc = deinterlace.inverseTelecine
            ? "IVTC (\(deinterlace.inverseTelecineIsHardware ? "GPU" : "CPU")) + " : ""
        let label = ivtc + "\(deinterlace.filter) (\(deinterlace.isHardware ? "GPU" : "CPU"))"
        guard let rate = sourceFrameRate, rate > 0 else { return label }
        return label + " → " + FrameRateFormat.fps(rate * deinterlace.outputFrameRateFactor)
    }

    /// The engine's declared VIDEO bitrate when the container carries one; the source-wide figure from
    /// Jellyfin otherwise, which is what this row showed before and is close enough to be worth keeping.
    private var videoBitrate: Int? {
        if player.sourceVideoBitrate > 0 { return Int(player.sourceVideoBitrate) }
        // Under a transcode the file's figure is not the stream's; the live section carries what arrives.
        return Self.fileFactsDescribePlayback(playMethod: playMethod) ? facts.bitrate : nil
    }

    /// Source video range refined with the DV profile. When the engine clamps `videoFormat` to `.sdr`
    /// (DV/HDR10 source on an SDR panel, or Match Content off), render "Source → Target". The profile comes
    /// from the engine's dvcC read first; Jellyfin's copy is the fallback.
    private var videoRangeLabel: String {
        Self.videoRangeLabel(
            source: player.sourceVideoFormat,
            presented: player.videoFormat,
            dvProfile: player.sourceDVProfile ?? fileVideoStream?.dvProfile,
            conversion: player.dolbyVisionConversion)
    }

    /// A Profile 7 presented as Dolby Vision is served as Profile 8.1, so the target names that profile
    /// rather than repeating the source's (AE#459).
    static func videoRangeLabel(
        source sourceFormat: VideoFormat,
        presented: VideoFormat,
        dvProfile: Int?,
        conversion: DolbyVisionConversion?
    ) -> String {
        let source = formatLabel(sourceFormat, dvProfile: dvProfile)
        if presented == .dolbyVision, conversion == .profile7ToProfile81 {
            return "\(source) → P8.1"
        }
        let effective = formatLabel(presented, dvProfile: dvProfile)
        if source == effective {
            return source
        }
        return "\(source) → \(effective)"
    }

    // MARK: - Labels

    private var backendLabel: String {
        switch player.playbackBackend {
        case .native:
            return String(localized: "player.stats.backend.native", defaultValue: "Native (AVPlayer)")
        case .software:
            return String(localized: "player.stats.backend.software", defaultValue: "Software (dav1d / FFmpeg)")
        case .aether, .none, .audio:
            // .aether is legacy (no longer dispatched to); .audio drives its own music UI, not this video overlay. Neither can surface here, so collapse to the placeholder.
            return "—"
        }
    }

    private static func formatLabel(_ format: VideoFormat, dvProfile: Int?) -> String {
        let base: String
        switch format {
        case .sdr:         base = "SDR"
        case .hdr10:       base = "HDR10"
        case .hdr10Plus:   base = "HDR10+"
        case .dolbyVision: base = "Dolby Vision"
        case .hlg:         base = "HLG"
        }
        if format == .dolbyVision, let p = dvProfile {
            return "\(base) P\(p)"
        }
        return base
    }

    // MARK: - Formatters

    private static func channelLayoutLabel(_ channels: Int) -> String {
        switch channels {
        case 1: return String(localized: "tech.channels.mono", defaultValue: "Mono")
        case 2: return String(localized: "tech.channels.stereo", defaultValue: "Stereo")
        case 6: return "5.1"
        case 8: return "7.1"
        default: return "\(channels)ch"
        }
    }

    static func formatSampleRate(_ hz: Int) -> String {
        hz % 1000 == 0 ? "\(hz / 1000) kHz" : String(format: "%.1f kHz", Double(hz) / 1000)
    }

    private static func formatBitrate(_ bps: Int) -> String {
        let mbps = Double(bps) / 1_000_000
        if mbps >= 1 { return String(format: "%.1f Mbps", mbps) }
        return "\(bps / 1000) Kbps"
    }

    private static func formatBitratePair(instant: Double?, average: Double?, locale: Locale) -> String {
        let inst = formatRate(instant, locale: locale)
        let avg = formatRate(average, locale: locale)
        let label = String(localized: "player.stats.average", defaultValue: "avg", locale: locale)
        return "\(inst)  ·  \(label) \(avg)"
    }

    /// The cache half only where the engine keeps one: the remote-HLS bypass has AVPlayer's buffer and no
    /// engine cache, and a half that can never fill reads as broken (upstream #87).
    static func formatBufferPair(seconds: Double?, cachedBytes: Int64?, locale: Locale) -> String {
        let sec = seconds.map { "+" + formatCompactBuffer($0, locale: locale) } ?? "—"
        guard let cachedBytes else { return sec }
        let total = String(localized: "player.stats.cacheTotal", defaultValue: "Total cache", locale: locale)
        return "\(sec)  ·  \(total) \(formatByteCount(cachedBytes, locale: locale))"
    }

    static func formatNetworkPair(mbps: Double?, transferred: Int64?, locale: Locale) -> String {
        let m = formatRate(mbps, locale: locale)
        let t = transferred.map { Self.formatByteCount($0, locale: locale) } ?? "—"
        return "\(m)  ·  \(t)"
    }

    private static func formatAVGap(_ ms: Double) -> String {
        return String(format: "%.0f ms", ms)
    }

    /// Tints the A/V-gap value by magnitude; thresholds mirror the engine's `abs(gapMs) > 50` warn-log site.
    private static func avGapColor(_ ms: Double) -> Color {
        let abs = Swift.abs(ms)
        if abs < 50 { return .green }
        if abs < 150 { return .yellow }
        return .red
    }

    static func formatByteCount(_ bytes: Int64, locale: Locale) -> String {
        guard bytes >= 0 else { return "—" }
        let (divisor, unit): (Int64, String) = switch bytes {
        case (1 << 30)...: (1 << 30, "GiB")
        case (1 << 20)...: (1 << 20, "MiB")
        case (1 << 10)...: (1 << 10, "KiB")
        default: (1, "B")
        }
        let value = Double(bytes) / Double(divisor)
        return value.formatted(.number.precision(.fractionLength(0...2)).locale(locale)) + " " + unit
    }
}

/// Visual-only highlight (fill + accent stroke) for the up/down cursor's section; not focusable (AVKit-host gesture recognizers eat arrow presses before the focus engine), so the cursor is driven by the same @objc handlers that drive scrollTo.
private struct StatsSectionHighlight: ViewModifier {
    let isCurrent: Bool

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(isCurrent ? Color.Theme.focusFill : .clear)
            )
            .focusStroke(cornerRadius: 12, isFocused: isCurrent)
            .animation(.easeInOut(duration: 0.18), value: isCurrent)
    }
}
