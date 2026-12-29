import SwiftUI
import Charts

struct StatisticsLiveView: View {
    let model: StatisticsViewModel
    let openMap: () -> Void
    let openSession: (StatisticsLivePlaybackTarget) -> Void

    var body: some View {
        if let streams = model.streams {
            VStack(alignment: .leading, spacing: 24) {
                StatisticsMetricGrid(metrics: [
                    .init(title: String(localized: "stats.live.streams", defaultValue: "Active streams"), value: String(streams.count), symbol: "play.rectangle"),
                    .init(title: String(localized: "stats.live.playing", defaultValue: "Playing"), value: String(streams.filter { $0.paused == false }.count), symbol: "play.fill", tint: .blue),
                    .init(title: String(localized: "stats.live.paused", defaultValue: "Paused"), value: String(streams.filter { $0.paused == true }.count), symbol: "pause.fill", tint: .amber),
                    .init(title: "Direct Play", value: String(streams.filter { $0.method == .directPlay }.count), symbol: "checkmark.circle", tint: .mint)
                ])
                if model.failure != nil {
                    Text("stats.live.stale").font(.footnote).foregroundStyle(.secondary)
                }

                if streams.isEmpty {
                    StatisticsUnavailable(title: String(localized: "stats.live.empty", defaultValue: "No active streams"),
                        message: String(localized: "stats.live.emptyNote", defaultValue: "Jellyfin is not reporting any playing content on this server."), symbol: "tv")
                        .accessibilityIdentifier("statistics.live.empty")
                } else {
                    StatisticsSessionPosters(model: model, itemIDs: streams.compactMap(\.itemID)) { posters in
                        LazyVGrid(columns: [.init(.adaptive(minimum: cardWidth), alignment: .top)], spacing: 18) {
                            ForEach(streams) { stream in
                                let key = stream.itemID.flatMap(JellyfinStatisticsService.posterItemKey)
                                Button { openSession(stream.target) } label: {
                                    StatisticsStreamCard(stream: stream, poster: key.flatMap { posters[$0] },
                                                         area: model.liveMap?.areas[stream.id])
                                }
                                #if os(tvOS)
                                .buttonStyle(.card)
                                #else
                                .buttonStyle(.plain)
                                #endif
                                .accessibilityHint(Text("stats.live.openSession"))
                                .accessibilityIdentifier("statistics.live.session")
                            }
                        }
                        if let map = model.liveMap {
                            StatisticsLiveMapView(snapshot: map, posters: posters, openMap: openMap, openSession: openSession)
                        }
                    }
                }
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

/// When the sheet containing Statistics is covered, polling moves here with the same profile-bound model.
struct StatisticsLiveMapScreen: View {
    let model: StatisticsViewModel
    let serverName: String
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State private var selectedSession: StatisticsLivePlaybackTarget?
    @State private var selectedViewer: StatisticsLiveMap.ViewerChoice?

    private func chooseViewer(_ choice: StatisticsLiveMap.ViewerChoice) {
        guard model.role == .administrator, let sessions = model.liveMap?.sessions(for: choice) else { return }
        if sessions.count == 1 {
            selectedSession = sessions.first?.target
        } else if sessions.count > 1 {
            selectedViewer = choice
        }
    }

    var body: some View {
        Group {
            if model.role == .administrator, let map = model.liveMap, !map.pins.isEmpty {
                StatisticsSessionPosters(model: model, itemIDs: model.streams?.compactMap(\.itemID) ?? []) { posters in
                    StatisticsLiveMapView(snapshot: map, posters: posters, openMap: nil, chooseViewer: chooseViewer) {
                        selectedSession = $0
                    }
                }
            } else {
                VStack(spacing: 16) {
                    ProgressView()
                    Button("common.close") { dismiss() }
                }
            }
        }
        .detailDestination(item: $selectedSession) { target in
            StatisticsLiveSessionView(model: model, target: target, serverName: serverName)
        }
        .confirmationDialog("stats.live.mapChooseSession", isPresented: Binding(
            get: { selectedViewer != nil }, set: { if !$0 { selectedViewer = nil } }
        ), titleVisibility: .visible) {
            if let selectedViewer, let map = model.liveMap, model.role == .administrator {
                ForEach(map.sessions(for: selectedViewer)) { stream in
                    let label = [stream.title, stream.client, stream.device].compactMap { $0 }.joined(separator: " · ")
                    Button(label) {
                        guard model.role == .administrator,
                              model.liveMap?.sessions(for: selectedViewer).contains(where: {
                                  $0.target.matches(stream.target)
                              }) == true else { return }
                        selectedSession = stream.target
                    }
                }
            }
            Button("common.cancel", role: .cancel) {}
        }
        .opacity(model.requiresRevalidation || scenePhase == .background ? 0 : 1)
        .allowsHitTesting(!model.requiresRevalidation)
        .accessibilityHidden(model.requiresRevalidation || scenePhase == .background)
        .task(id: scenePhase == .background) {
            guard scenePhase != .background else { model.enterBackground(); return }
            await model.followSelection()
        }
        .onChange(of: !model.isLoading && (model.role != .checking || model.failure != nil)
                  && (model.liveMap?.pins.isEmpty ?? true), initial: true) { _, empty in
            if empty { dismiss() }
        }
    }
}

private struct StatisticsStreamCard: View {
    let stream: StatisticsLiveStream
    let poster: URL?
    let area: StatisticsGeoArea?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        StatisticsPanel(title: stream.userName ?? String(localized: "stats.user.unknown", defaultValue: "Unknown user"),
                        avatar: .statistics(name: stream.userName, url: stream.avatarURL)) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 14) {
                    StatisticsPoster(url: poster, width: 72)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(stream.title).font(.title3.bold()).fixedSize(horizontal: false, vertical: true)
                        if let subtitle = stream.subtitle { Text(subtitle).foregroundStyle(.secondary) }
                        Label(statusTitle, systemImage: statusSymbol).foregroundStyle(.secondary)
                        StatisticsMethodBadge(method: stream.method)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.forward").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .accessibilityHidden(true)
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
                Label(area?.title ?? stream.network.title,
                      systemImage: area?.symbol ?? (stream.network == .local ? "network" : "location.slash"))
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline)
            .accessibilityElement(children: .combine)
        }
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

struct StatisticsLiveSessionView: View {
    let model: StatisticsViewModel
    let target: StatisticsLivePlaybackTarget
    let serverName: String
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.pageBackground) private var pageBackground
    @Environment(\.colorScheme) private var colorScheme
    @State private var details: StatisticsLiveSessionDetails?
    @State private var phase = Phase.loading
    @State private var observationID: Int64?
    @State private var reload = UUID()
    @State private var pendingAction: PendingAction?
    @State private var feedback: LocalizedStringResource?
    @State private var showingStop = false
    @State private var showingMessage = false
    @State private var showingMap = false
    @State private var message = ""

    private enum Phase { case loading, current, stale, ended, denied }

    private struct Refresh: Hashable {
        let revision: UUID
        let active: Bool
    }

    private struct PendingAction: Identifiable {
        let id = UUID()
        let action: StatisticsLiveAction
        let access: StatisticsLiveSessionAccess
    }

    var body: some View {
        page
            .background { pageBackground.ignoresSafeArea() }
            .task(id: Refresh(revision: reload, active: scenePhase == .active && !showingMap)) {
                if scenePhase == .active && !showingMap { await followSession() }
            }
            .statisticsMapDestination(isPresented: $showingMap) {
                if let details, let area = details.access?.area, area.point != nil {
                    StatisticsSessionMap(area: area, stream: details.stream, openMap: nil)
                        .task(id: scenePhase == .active) {
                            if scenePhase == .active { await followSession() }
                        }
                } else {
                    Color.clear.onAppear { showingMap = false }
                }
            }
            .task(id: scenePhase == .active ? pendingAction?.id : nil) {
                if scenePhase == .active, let pendingAction { await send(pendingAction) }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active {
                    pendingAction = nil
                    if self.phase == .current { self.phase = .stale }
                }
            }
            .confirmationDialog("stats.live.confirmStop", isPresented: $showingStop, titleVisibility: .visible) {
                Button("stats.live.stop", role: .destructive) { queue(.stop) }
                Button("common.cancel", role: .cancel) { }
            } message: { Text("stats.live.stopNote") }
            .sheet(isPresented: $showingMessage) { messageComposer }
    }

    @ViewBuilder private var page: some View {
        #if os(tvOS)
        TVSettingsPage(title: Text("stats.live.sessionDetails")) { content }
        #else
        ScrollView {
            content.padding(22).frame(maxWidth: 850).frame(maxWidth: .infinity)
        }
        .navigationTitle("stats.live.sessionDetails")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #endif
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 24) {
            if phase == .ended || phase == .denied {
                ContentUnavailableView(phase == .ended ? "stats.live.sessionEnded" : "stats.live.sessionDenied",
                                       systemImage: phase == .ended ? "checkmark.circle" : "lock.shield")
            } else if let details {
                if phase == .stale { refreshNotice }
                mediaHeader(details.stream)
                controls(details)
                playback(details)
                connection(details.stream, area: details.access?.area)
                streamDetails(details)
            } else if phase == .stale {
                refreshNotice
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
    }

    private var refreshNotice: some View {
        StatisticsPanel(title: String(localized: "stats.live.sessionStale", defaultValue: "Could not refresh the session"),
                        symbol: "exclamationmark.triangle", tint: .amber) {
            Button("stats.error.retry") { reload = UUID() }.buttonStyle(.glass)
        }
    }

    private func mediaHeader(_ stream: StatisticsLiveStream) -> some View {
        StatisticsSessionPosters(model: model, itemIDs: stream.itemID.map { [$0] } ?? []) { posters in
            let poster = stream.itemID.flatMap(JellyfinStatisticsService.posterItemKey).flatMap { posters[$0] }
            StatisticsPanel(title: stream.userName ?? String(localized: "stats.user.unknown", defaultValue: "Unknown user"),
                            avatar: .statistics(name: stream.userName, url: stream.avatarURL)) {
                HStack(alignment: .center, spacing: 18) {
                    StatisticsPoster(url: poster, width: 96)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(stream.title).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                        if let subtitle = stream.subtitle {
                            let episode = [stream.seasonNumber.map { "S" + String(format: "%02d", $0) },
                                           stream.episodeNumber.map { "E" + String(format: "%02d", $0) }].compactMap(\.self).joined(separator: " ")
                            Text([episode, subtitle].filter { !$0.isEmpty }.joined(separator: " · ")).foregroundStyle(.secondary)
                        }
                        if let year = stream.productionYear, year > 0 { Text(verbatim: String(year)).foregroundStyle(.secondary) }
                        if let paused = stream.paused {
                            Label(paused ? "stats.live.paused" : "stats.live.playing", systemImage: paused ? "pause.circle" : "play.circle")
                                .foregroundStyle((paused ? StatisticsTint.amber : .mint).color(in: colorScheme))
                        }
                        StatisticsMethodBadge(method: stream.method)
                    }
                    Spacer(minLength: 0)
                }
                if let progress = stream.progress {
                    StatisticsMeter(fraction: progress, color: StatisticsTint.blue.color(in: colorScheme))
                    Text(StatisticsFormatting.percent(progress)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func controls(_ details: StatisticsLiveSessionDetails) -> some View {
        let available = phase == .current && pendingAction == nil && scenePhase == .active
            && observationID == details.access?.observation?.id
        let playback = details.access?.canControlPlayback == true
        let messaging = details.access?.canDisplayMessage == true
        let paused = details.stream.paused == true
        return StatisticsPanel(title: String(localized: "stats.live.controls", defaultValue: "Remote controls"),
                               symbol: "dot.radiowaves.left.and.right", tint: .violet) {
            ViewThatFits(in: .horizontal) {
                HStack { controlButtons(available: available, playback: playback, messaging: messaging, paused: paused) }
                VStack(alignment: .leading, spacing: 12) {
                    controlButtons(available: available, playback: playback, messaging: messaging, paused: paused)
                }
            }
            if details.access == nil {
                Text("stats.live.controlsNeedServer").font(.subheadline).foregroundStyle(.secondary)
            } else if !playback || !messaging {
                Text("stats.live.controlsLimited").font(.subheadline).foregroundStyle(.secondary)
            }
            if pendingAction != nil { ProgressView() }
            if let feedback { Text(feedback).font(.subheadline).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private func controlButtons(available: Bool, playback: Bool, messaging: Bool, paused: Bool) -> some View {
        Button { queue(paused ? .resume : .pause) } label: {
            Label(paused ? "stats.live.resume" : "stats.live.pause", systemImage: paused ? "play.fill" : "pause.fill")
        }
        .buttonStyle(.glass).disabled(!available || !playback)
        .accessibilityIdentifier("statistics.live.togglePlayback")
        Button { showingStop = true } label: { Label("stats.live.stop", systemImage: "stop.fill") }
            .buttonStyle(.glass).disabled(!available || !playback)
            .accessibilityIdentifier("statistics.live.stop")
        Button {
            message = ""
            showingMessage = true
        } label: { Label("stats.live.message", systemImage: "text.bubble") }
        .buttonStyle(.glass).disabled(!available || !messaging)
        .accessibilityIdentifier("statistics.live.message")
    }

    private var messageComposer: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("stats.live.message").font(.title2.bold())
            TextField("stats.live.messagePlaceholder", text: $message)
                .accessibilityIdentifier("statistics.live.messageText")
            HStack {
                Button("common.cancel") { showingMessage = false }.buttonStyle(.glass)
                Spacer()
                Button("stats.live.send") {
                    queue(.message(message))
                    showingMessage = false
                    message = ""
                }
                .buttonStyle(.glassProminent)
                .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(28)
        .frame(minWidth: 300, maxWidth: 600)
        #if os(iOS)
        .presentationDetents([.medium])
        #endif
    }

    private func playback(_ details: StatisticsLiveSessionDetails) -> some View {
        let stream = details.stream
        let observation = details.access?.observation
        return StatisticsPanel(title: String(localized: "stats.live.playback", defaultValue: "Playback"), symbol: "clock", tint: .blue) {
            LabeledContent("stats.live.startedAt", value: date(observation?.startedAt))
            if let observation, observation.startedAt == nil {
                LabeledContent("stats.live.observedSince", value: date(observation.observedSince))
            }
            LabeledContent("stats.live.activeTime", value: StatisticsFormatting.duration(observation?.activeMs.map { $0 / 1000 }))
            LabeledContent("stats.live.mediaPosition", value: StatisticsFormatting.duration(stream.positionTicks.map { $0 / 10_000_000 }))
            LabeledContent("stats.live.mediaDuration", value: StatisticsFormatting.duration(stream.runtimeTicks.map { $0 / 10_000_000 }))
        }
    }

    private func connection(_ stream: StatisticsLiveStream, area: StatisticsGeoArea?) -> some View {
        StatisticsPanel(title: String(localized: "stats.live.connection", defaultValue: "Server and device"), symbol: "server.rack", tint: .blue) {
            LabeledContent("stats.live.server", value: serverName)
            LabeledContent("stats.live.client", value: stream.client ?? "—")
            if let version = stream.clientVersion { LabeledContent("stats.live.clientVersion", value: version) }
            LabeledContent("stats.live.device", value: stream.device ?? "—")
            if let type = stream.deviceType { LabeledContent("stats.live.deviceType", value: type) }
            LabeledContent("stats.live.location", value: area?.title ?? stream.network.title)
            if let area, area.point != nil {
                StatisticsSessionMap(area: area, stream: stream) { showingMap = true }
            }
        }
    }

    private func streamDetails(_ details: StatisticsLiveSessionDetails) -> some View {
        let stream = details.stream
        let media = stream.media
        let observation = details.access?.observation
        let observedBitrate = StatisticsPlaybackMethod(observation?.playbackMethod) == stream.method && stream.method != .unknown
            ? observation?.advertisedBitrate : nil
        let isSource = stream.bitrate != nil ? stream.bitrateIsSource : observation?.bitrateSource == "sourceAdvertised"
        return StatisticsPanel(title: String(localized: "stats.live.streamDetails", defaultValue: "Stream details"),
                               symbol: "speedometer", tint: .mint) {
            StatisticsMethodBadge(method: stream.method)
            if let bitrate = stream.bitrate ?? observedBitrate {
                LabeledContent(isSource ? "stats.live.sourceBitrate" : "stats.live.streamBitrate",
                               value: StatisticsFormatting.bitrate(bitrate))
            }
            if media.sourceContainer != nil || media.outputContainer != nil {
                StatisticsLiveTrackComparison(title: "stats.live.container", fields: [
                    .init("stats.live.container", media.sourceContainer, media.outputContainer)
                ], showsFieldName: false)
            }
            StatisticsLiveTrackComparison(title: "stats.live.video", source: media.sourceVideo, output: media.outputVideo, video: true)
            StatisticsLiveTrackComparison(title: "stats.live.audio", source: media.sourceAudio, output: media.outputAudio, video: false)
            VStack(alignment: .leading, spacing: 8) {
                Text("stats.live.subtitles").font(.headline)
                if let subtitle = media.subtitle {
                    Text([subtitle.codec?.uppercased(), subtitle.language].compactMap(\.self).joined(separator: " · "))
                } else {
                    Text(media.subtitlesOff ? "stats.live.subtitlesOff" : "stats.value.unavailable").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func date(_ date: Date?) -> String { date?.formatted(date: .abbreviated, time: .standard) ?? "—" }

    private func followSession() async {
        while !Task.isCancelled {
            await refresh()
            if phase == .ended || phase == .denied { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }

    private func refresh() async {
        do {
            let updated = try await model.liveSession(target)
            try Task.checkCancellation()
            if let updated {
                let newID = updated.access?.observation?.id
                if let observationID, let newID, observationID != newID {
                    details = nil
                    phase = .ended
                } else {
                    observationID = observationID ?? newID
                    details = updated
                    phase = .current
                }
            } else {
                details = nil
                phase = .ended
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            if case StatisticsServiceError.accessDenied = error {
                details = nil
                phase = .denied
            } else if let api = error as? APIError, api.isUnauthorized {
                details = nil
                phase = .denied
            } else {
                phase = .stale
            }
        }
    }

    private func queue(_ action: StatisticsLiveAction) {
        guard phase == .current, scenePhase == .active, pendingAction == nil, let access = details?.access,
              observationID == access.observation?.id else { return }
        feedback = nil
        pendingAction = PendingAction(action: action, access: access)
    }

    private func send(_ request: PendingAction) async {
        defer { if pendingAction?.id == request.id { pendingAction = nil } }
        do {
            try await model.sendLiveAction(request.action, access: request.access)
            try Task.checkCancellation()
            feedback = "stats.live.commandSent"
            reload = UUID()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            feedback = (error as? StatisticsLiveCommandError)?.message ?? "stats.live.commandFailed"
            reload = UUID()
        }
    }
}

private struct StatisticsLiveTrackComparison: View {
    struct Field: Identifiable {
        let id: String
        let source: String?
        let output: String?

        init(_ id: String, _ source: String?, _ output: String?) {
            self.id = id
            self.source = source
            self.output = output
        }
    }

    let title: LocalizedStringKey
    let fields: [Field]
    let showsFieldName: Bool

    init(title: LocalizedStringKey, fields: [Field], showsFieldName: Bool = true) {
        self.title = title
        self.fields = fields.filter { $0.source != nil || $0.output != nil }
        self.showsFieldName = showsFieldName
    }

    init(title: LocalizedStringKey, source: StatisticsLiveMedia.Track?, output: StatisticsLiveMedia.Track?, video: Bool) {
        var fields = [Field("detail.tech.codec", source?.codec?.uppercased(), output?.codec?.uppercased())]
        if video {
            fields += [
                Field("detail.tech.resolution", Self.resolution(source), Self.resolution(output)),
                Field("detail.tech.framerate", Self.frameRate(source), Self.frameRate(output)),
                Field("stats.live.dynamicRange", source?.range, output?.range),
                Field("stats.live.profile", source?.profile, output?.profile),
                Field("stats.live.color", Self.color(source), Self.color(output))
            ]
        } else {
            fields += [
                Field("detail.tech.channels", source?.channels.map { $0.formatted() }, output?.channels.map { $0.formatted() }),
                Field("stats.live.trackLanguage", source?.language, output?.language),
                Field("stats.live.sampleRate", Self.sampleRate(source), Self.sampleRate(output))
            ]
        }
        fields.append(Field("detail.tech.bitrate", Self.bitrate(source), Self.bitrate(output)))
        self.init(title: title, fields: fields)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            if fields.isEmpty {
                Text("stats.value.unavailable").foregroundStyle(.secondary)
            } else {
                let paired = fields.filter { $0.source != nil && $0.output != nil }
                if !paired.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        comparison(paired, stacked: false).fixedSize(horizontal: showsFieldName, vertical: false)
                        comparison(paired, stacked: true)
                    }
                }
                singleColumn(fields.filter { $0.output == nil }, title: "stats.live.sourceTrack", value: \.source)
                singleColumn(fields.filter { $0.source == nil }, title: "stats.live.outputTrack", value: \.output)
            }
        }
    }

    private func comparison(_ fields: [Field], stacked: Bool) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
            GridRow {
                if showsFieldName && !stacked { Color.clear.frame(width: 0, height: 0).accessibilityHidden(true) }
                Text("stats.live.sourceTrack").font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("stats.live.outputTrack").font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(fields) { field in
                if showsFieldName && stacked {
                    Text(LocalizedStringKey(field.id)).font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                GridRow {
                    if showsFieldName && !stacked { Text(LocalizedStringKey(field.id)).foregroundStyle(.secondary) }
                    Text(field.source ?? "").monospacedDigit()
                    Text(field.output ?? "").monospacedDigit()
                }
            }
        }
        .font(.subheadline)
    }

    @ViewBuilder private func singleColumn(_ rows: [Field], title: LocalizedStringKey, value: KeyPath<Field, String?>) -> some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                ForEach(rows) { field in
                    if let text = field[keyPath: value] {
                        if showsFieldName {
                            LabeledContent { Text(text).monospacedDigit() } label: {
                                Text(LocalizedStringKey(field.id)).foregroundStyle(.secondary)
                            }
                        } else {
                            Text(text)
                        }
                    }
                }
            }
            .font(.subheadline)
        }
    }

    private static func frameRate(_ track: StatisticsLiveMedia.Track?) -> String? {
        track?.framesPerSecond.map { $0.formatted(.number.precision(.fractionLength(0...3))) }
    }

    private static func bitrate(_ track: StatisticsLiveMedia.Track?) -> String? {
        guard let bits = track?.bitrate, bits > 0 else { return nil }
        let value = bits < 1_000_000 ? (Double(bits) / 1000).formatted(.number.precision(.fractionLength(0...1))) + " kbps"
                                    : StatisticsFormatting.bitrate(bits)
        return (track?.sampledBitrate == true ? "≈ " : "") + value
    }

    private static func resolution(_ track: StatisticsLiveMedia.Track?) -> String? {
        guard let width = track?.width, let height = track?.height, width > 0, height > 0 else { return nil }
        return "\(width)×\(height)"
    }

    private static func color(_ track: StatisticsLiveMedia.Track?) -> String? {
        let values = [track?.colorSpace, track?.bitDepth.map { String(localized: "stats.live.bitDepth %lld", defaultValue: "\($0)-bit") }].compactMap(\.self)
        return values.isEmpty ? nil : values.joined(separator: " · ")
    }

    private static func sampleRate(_ track: StatisticsLiveMedia.Track?) -> String? {
        track?.sampleRate.map { (Double($0) / 1000).formatted(.number.precision(.fractionLength(0...2))) + " kHz" }
    }
}

struct StatisticsTrafficView: View {
    let streams: [StatisticsLiveStream]?
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let streams {
                let bitrates = streams.compactMap(\.bitrate)
                StatisticsHeading(title: String(localized: "stats.traffic.current"), symbol: "speedometer", tint: .blue)
                StatisticsMetricGrid(metrics: [
                    .init(title: String(localized: "stats.traffic.known", defaultValue: "Streams with a reported bitrate"), value: "\(bitrates.count) / \(streams.count)", symbol: "play.rectangle"),
                    .init(title: String(localized: "stats.traffic.mean", defaultValue: "Mean in this snapshot"), value: StatisticsFormatting.bitrate(bitrates.isEmpty ? nil : Int(bitrates.reduce(Int64(0)) { $0 + Int64($1) } / Int64(bitrates.count))), symbol: "speedometer", tint: .mint),
                    .init(title: String(localized: "stats.traffic.peak", defaultValue: "Maximum in this snapshot"), value: StatisticsFormatting.bitrate(bitrates.max()), symbol: "arrow.up.right", tint: .pink)
                ])
                StatisticsNotice(text: String(localized: "stats.traffic.bitrateNote", defaultValue:
                    "Encoded source or transcode bitrate, when reported; not measured network speed or a historical peak. No byte estimate is made from the playback position."))
            }
            StatisticsUnavailable(title: String(localized: "stats.traffic.notMeasured", defaultValue: "Bytes are not measured"),
                    message: String(localized: "stats.traffic.explanation", defaultValue:
                        "Jellyfin and Playback Reporting do not return transferred bytes per session. Total traffic, its trend and usage per user require a continuous server source. Missing data does not mean zero traffic."), symbol: "network.slash")
        }
    }
}

struct StatisticsDashboardTrafficView: View {
    let page: StatisticsDashboardPage<StatisticsDashboardTraffic>
    var admin: StatisticsViewModel?
    @State private var sort: StatisticsTrafficSort = .estimate
    @State private var ascending = false
    @Environment(\.colorScheme) private var colorScheme

    private let measured = String(localized: "stats.traffic.measuredBytes", defaultValue: "Measured bytes")
    private let estimated = String(localized: "stats.traffic.combinedEstimate", defaultValue: "Estimated traffic")
    private var data: StatisticsDashboardTraffic { page.data }
    private var showsMeasurement: Bool { data.meterEnabled || data.totals.measuredBytes != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if admin == nil {
                StatisticsHeading(title: String(localized: "stats.personal.traffic"), symbol: "arrow.up.arrow.down.circle", tint: .blue)
            }
            totals
            VStack(alignment: .leading, spacing: 8) {
                if showsMeasurement, let available = data.totals.eligibleRequests, let measured = data.totals.measuredRequests {
                    Text("stats.traffic.requestCoverage \(measured) \(available)")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let active = data.totals.activeStreamMs, active > 0 {
                    let covered = StatisticsFormatting.duration((data.totals.bitrateCoveredMs ?? 0) / 1000)
                    Text("stats.traffic.bitrateCoverage \(covered) \(StatisticsFormatting.duration(active / 1000))")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                StatisticsNotice(text: String(localized: "stats.traffic.combinedNote", defaultValue:
                    "Traffic estimates use available bitrates and playback time. When only a session total is available, it is assigned to its UTC start date."))
            }
            if data.days.contains(where: { $0.combinedEstimate != nil || $0.measuredBytes != nil }) {
                StatisticsPanel(title: page.bucket == .month
                                ? String(localized: "stats.traffic.monthly", defaultValue: "Traffic by month (UTC)")
                                : String(localized: "stats.traffic.daily", defaultValue: "Traffic by day (UTC)"),
                                symbol: "chart.bar.xaxis", tint: .blue) {
                    trend
                }
            }
            if let admin, admin.role == .administrator, let users = data.users, !users.isEmpty {
                StatisticsPanel(title: String(localized: "stats.traffic.byUser", defaultValue: "Traffic by user"),
                                symbol: "person.2", tint: .violet) {
                    let sorted = sort.sorted(users, ascending: ascending) { $0.name ?? admin.userName($0.userId ?? "") }
                    trafficSorting
                    if data.nextUser != nil {
                        Text("stats.traffic.loadedUsers").font(.caption).foregroundStyle(.secondary)
                    }
                    VStack(spacing: 12) {
                        ForEach(sorted) { user in
                            if user.id != sorted.first?.id { Divider() }
                            trafficRow(user, admin: admin)
                        }
                    }
                }
                if data.nextUser != nil {
                    StatisticsLoadMore(isLoading: admin.isLoading) { await admin.loadMoreTrafficUsers() }
                }
            }
        }
    }

    private var trafficSorting: some View {
        statisticsGlassMenu(selected: sort != .estimate || ascending) {
            Picker("stats.sort.titleLabel", selection: $sort) {
                ForEach(StatisticsTrafficSort.allCases.filter { $0 != .measured || showsMeasurement }, id: \.self) {
                    Text($0.title).tag($0)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Picker("stats.traffic.order", selection: $ascending) {
                Label("stats.traffic.descending", systemImage: "arrow.down").tag(false)
                Label("stats.traffic.ascending", systemImage: "arrow.up").tag(true)
            }
            .pickerStyle(.inline)
        } label: {
            Label(sort.title, systemImage: ascending ? "arrow.up" : "arrow.down")
        }
        .onChange(of: showsMeasurement) { if !showsMeasurement && sort == .measured { sort = .estimate } }
    }

    private func trafficRow(_ user: StatisticsTrafficSample, admin: StatisticsViewModel) -> some View {
        let name = user.name ?? admin.userName(user.userId ?? "")
        return HStack(alignment: .top, spacing: 12) {
            StatisticsUserAvatar(userID: user.userId, name: name, users: admin.users)
            VStack(alignment: .leading, spacing: 8) {
                Text(name).font(.subheadline.weight(.semibold))
                volume(estimated, bytes: user.combinedEstimate, total: data.totals.combinedEstimate, tint: .amber)
                if showsMeasurement {
                    volume(measured, bytes: user.measuredBytes, total: data.totals.measuredBytes, tint: .blue)
                }
            }
        }
        .accessibilityElement(children: .combine)
        #if os(tvOS)
        .focusable()
        #endif
    }

    private func volume(_ title: String, bytes: Int64?, total: Int64?, tint: StatisticsTint) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            LabeledContent(title) {
                Text(StatisticsFormatting.bytes(bytes)).fontWeight(.semibold).monospacedDigit()
                    .foregroundStyle(tint.color(in: colorScheme))
            }
            .font(.caption)
            if let bytes, let total, total > 0, bytes >= 0, bytes <= total {
                StatisticsMeter(fraction: Double(bytes) / Double(total), color: tint.color(in: colorScheme))
            }
        }
    }

    private var totals: some View {
        let total = data.totals
        var metrics: [StatisticsMetric] = [
            .init(title: estimated, value: StatisticsFormatting.bytes(total.combinedEstimate), symbol: "arrow.up.arrow.down.circle", tint: .amber)
        ]
        if showsMeasurement {
            metrics.append(.init(title: measured, value: StatisticsFormatting.bytes(total.measuredBytes), symbol: "arrow.down.to.line", tint: .blue))
        }
        if let sessions = total.activeSessions, sessions > 0 {
            metrics.append(.init(title: String(localized: "stats.history.sessions", defaultValue: "Recorded sessions"),
                                 value: sessions.formatted(), symbol: "play.rectangle", tint: .violet))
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
            (estimated, .amber, \.combinedEstimate),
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
