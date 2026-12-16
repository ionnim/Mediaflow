import SwiftUI

/// What the rung dialog needs to estimate sizes: the source's bitrate and size, and the runtime.
struct DownloadFacts: Equatable {
    let bitrate: Int?
    let size: Int64?
    let runtimeTicks: Int64?

    static func of(_ item: JellyfinItem, sourceID: String?, order: VersionOrder) -> DownloadFacts {
        let source = item.effectiveMediaSource(id: sourceID ?? VersionSelection(order: order).preferredSourceID(for: item))
        return DownloadFacts(bitrate: source?.bitrate, size: source?.size, runtimeTicks: item.runTimeTicks)
    }

    func estimate(for quality: StreamingQuality) -> Int64? {
        DownloadPlanner.estimatedBytes(quality: quality, sourceBitrate: bitrate,
                                       sourceSize: size ?? DownloadPlanner.bytes(at: bitrate, runtimeTicks: runtimeTicks),
                                       runtimeTicks: runtimeTicks)
    }
}

/// One movie or episode, or a whole season (upstream #81). `sourceID` is the version the page has
/// selected, nil where there is no choice; the dialog downloads exactly that one (upstream #200).
enum DownloadTarget: Identifiable {
    case item(JellyfinItem, sourceID: String?)
    /// `serverID` is the series' server in a combined Home (upstream #202).
    case season(seriesID: String, seasonID: String, serverID: String?)
    case series(JellyfinItem, seasons: [JellyfinItem], selectedSeasonID: String?)

    var id: String {
        switch self {
        case .item(let item, _): item.id
        case .season(_, let seasonID, _): "season-\(seasonID)"
        case .series(let item, _, _): "series-\(item.id)"
        }
    }

    var serverID: String? {
        switch self {
        case .item(let item, _), .series(let item, _, _): item.serverID
        case .season(_, _, let serverID): serverID
        }
    }
}

extension DownloadFailure {
    var message: String {
        switch self {
        case .notAllowed:
            String(localized: "downloads.error.notAllowed", defaultValue: "This server does not allow downloads for this user.")
        case .unauthorized:
            String(localized: "downloads.error.unauthorized", defaultValue: "The sign-in expired. Retry to continue.")
        case .noSpace:
            String(localized: "downloads.error.noSpace", defaultValue: "Not enough free space for this download.")
        case .network:
            String(localized: "downloads.error.network", defaultValue: "The download was interrupted.")
        case .server:
            String(localized: "downloads.error.server", defaultValue: "The server could not provide this download.")
        }
    }
}

#if !os(tvOS)
private struct DownloadRungDialog: ViewModifier {
    @Binding var target: DownloadTarget?
    @Environment(\.dependencies) private var dependencies
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var errorMessage: String?

    func body(content: Content) -> some View {
        content
            .menuPresentation(item: $target) { target in
                if let manager = dependencies.downloadManager {
                    let sheet = DownloadOptionsSheet(target: target, manager: manager) { requests, context, choice in
                        self.target = nil
                        Task {
                            do {
                                try await manager.enqueue(requests, quality: choice.quality, processTracks: choice.preparesMedia,
                                                          context: context, onQueued: dependencies.beginDownloadActivity)
                            } catch {
                                errorMessage = ErrorText.user(for: error)
                            }
                        }
                    }
                    #if os(iOS)
                    if horizontalSizeClass == .regular {
                        let height: CGFloat = 700
                        sheet
                            .frame(idealWidth: 620, maxWidth: 620, idealHeight: height, maxHeight: height)
                            .presentationSizing(.fitted)
                            .presentationDetents([.height(height)])
                    } else {
                        sheet
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .presentationSizing(.page)
                    }
                    #else
                    sheet.frame(width: 620, height: 640)
                    #endif
                }
            }
            .alert(errorMessage ?? "", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("common.ok") {}
            }
    }
}

private enum DownloadQualityChoice: Hashable {
    case quality(StreamingQuality)
    case selectedTracks

    var quality: StreamingQuality {
        switch self {
        case .quality(let quality): quality
        case .selectedTracks: .original
        }
    }

    var preparesMedia: Bool { self != .quality(.original) }

    var title: LocalizedStringKey {
        switch self {
        case .quality(let quality): LocalizedStringKey(quality.titleKey)
        case .selectedTracks: "downloads.options.selectedTracks"
        }
    }
}

private struct DownloadOptionsSheet: View {
    let target: DownloadTarget
    let manager: DownloadManager
    let onDownload: ([DownloadManager.Request], DownloadManager.OptionsContext, DownloadQualityChoice) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.appState) private var appState
    @State private var seasons: [JellyfinItem]
    @State private var seasonID: String?
    @State private var quality: DownloadQualityChoice = .quality(.original)
    @State private var audioID: String?
    @State private var subtitleIDs: Set<String>?
    @State private var options: Options?
    @State private var errorMessage: String?
    @State private var retry = 0

    private struct Options {
        let context: DownloadManager.OptionsContext
        let seasonID: String?
        let files: [File]
    }

    private struct File {
        let item: JellyfinItem
        let sourceID: String?
        let facts: DownloadFacts
        let streams: [MediaStream]

        init(item: JellyfinItem, sourceID: String?, order: VersionOrder) {
            self.item = item
            self.sourceID = sourceID ?? VersionSelection(order: order).preferredSourceID(for: item)
            facts = .of(item, sourceID: self.sourceID, order: order)
            streams = item.effectiveMediaStreams(id: self.sourceID) ?? []
        }
    }

    private struct Track: Identifiable {
        let id: String
        let title: String
        var indices: [String: Int] = [:]
    }

    init(target: DownloadTarget, manager: DownloadManager,
         onDownload: @escaping ([DownloadManager.Request], DownloadManager.OptionsContext, DownloadQualityChoice) -> Void) {
        self.target = target
        self.manager = manager
        self.onDownload = onDownload
        if case .series(_, let seasons, let selected) = target {
            let available = seasons.filter { !$0.isVirtual }
            _seasons = State(initialValue: available)
            _seasonID = State(initialValue: available.first(where: { $0.id == selected })?.id ?? available.first?.id)
        } else {
            _seasons = State(initialValue: [])
            _seasonID = State(initialValue: nil)
        }
    }

    private var currentOptions: Options? {
        guard let options, options.seasonID == seasonID, options.context.profile == appState.profileKey else { return nil }
        return options
    }

    var body: some View {
        VStack(spacing: 16) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if !seasons.isEmpty { seasonPicker }
                    if let options = currentOptions {
                        if options.files.isEmpty {
                            Text("downloads.options.noItems")
                                .frame(maxWidth: .infinity, minHeight: 100)
                                .foregroundStyle(.secondary)
                        } else {
                            qualityPicker(options)
                            audioPicker(options)
                            subtitlePicker(options)
                        }
                    } else if let errorMessage {
                        VStack(spacing: 14) {
                            Text(errorMessage).foregroundStyle(.secondary)
                            Button("home.retry") { retry += 1 }
                                .buttonStyle(.glass)
                        }
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 100)
                    } else {
                        ProgressView().frame(maxWidth: .infinity, minHeight: 100)
                    }
                }
                .padding(.bottom, 8)
            }
            .defaultScrollAnchor(.top)
            .scrollBounceBehavior(.basedOnSize)
            if let options = currentOptions, !options.files.isEmpty { downloadButton(options) }
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 12)
        .tint(.primary)
        .presentationBackground(Material.detailSheet)
        .task(id: "\(seasonID ?? "*")|\(retry)") { await loadOptions() }
        .onChange(of: appState.profileKey) { _, _ in dismiss() }
    }

    private var header: some View {
        Text("downloads.dialog.title")
            .font(.title3.weight(.semibold))
            .padding(.horizontal, 48)
            .frame(maxWidth: .infinity, minHeight: 44)
            .overlay(alignment: .trailing) {
                Button("common.close", systemImage: "xmark") { dismiss() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
            }
    }

    private var seasonPicker: some View {
        section("downloads.options.episodes") {
            Picker("downloads.options.episodes", selection: $seasonID) {
                Text("downloads.options.allSeasons").tag(nil as String?)
                ForEach(seasons) { season in Text(season.name).tag(Optional(season.id)) }
            }
            .pickerStyle(.menu)
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .accessibilityIdentifier("downloads.options.season")
        }
    }

    private func choices(_ options: Options) -> [DownloadQualityChoice] {
        let rates = options.files.map(\.facts.bitrate)
        let highest = rates.contains(nil) ? nil : rates.compactMap { $0 }.max()
        let rungs = DownloadRungOption.options(sourceBitrate: highest, sourceSize: nil, runtimeTicks: nil,
                                               canTranscodeVideo: options.context.canTranscodeVideo)
        var choices = rungs.map { DownloadQualityChoice.quality($0.quality) }
        if options.context.canTranscodeVideo { choices.insert(.selectedTracks, at: 1) }
        return choices
    }

    private func estimate(_ choice: DownloadQualityChoice, files: [File]) -> String {
        var total: Int64 = 0
        for file in files {
            guard let size = file.facts.estimate(for: choice.quality) else { return String(localized: "downloads.dialog.sizeUnknown") }
            let (next, overflow) = total.addingReportingOverflow(size)
            guard !overflow else { return String(localized: "downloads.dialog.sizeUnknown") }
            total = next
        }
        let size = total.formatted(.byteCount(style: .file))
        return choice.preparesMedia || files.contains(where: { $0.facts.size == nil }) ? "≈ \(size)" : size
    }

    private func qualityPicker(_ options: Options) -> some View {
        section("downloads.options.quality") {
            let rows = choices(options)
            ForEach(rows, id: \.self) { choice in
                if choice != rows.first { Divider().padding(.leading, 14) }
                Button {
                    if !choice.preparesMedia { audioID = nil }
                    quality = choice
                } label: {
                    row(Text(choice.title), detail: estimate(choice, files: options.files), selected: quality == choice)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(quality == choice ? .isSelected : [])
                .accessibilityIdentifier(choice == .selectedTracks ? "downloads.quality.selectedTracks" : "downloads.quality.\(choice.quality.rawValue)")
            }
        }
    }

    private func audioPicker(_ options: Options) -> some View {
        let audio = trackOptions(from: options.files, audio: true)
        let selected = audio.first { $0.id == audioID }
        return VStack(alignment: .leading, spacing: 8) {
            section("player.audio") {
                if options.context.canTranscodeVideo && !audio.isEmpty {
                    Menu {
                        Button {
                            audioID = nil
                        } label: {
                            choiceLabel(quality.preparesMedia ? Text("detail.tracks.automatic") : Text("downloads.options.embedded"),
                                        selected: audioID == nil)
                        }
                        ForEach(audio) { track in
                            Button {
                                if !quality.preparesMedia { quality = .selectedTracks }
                                audioID = track.id
                            } label: {
                                choiceLabel(Text(verbatim: trackTitle(track, total: options.files.count)), selected: audioID == track.id)
                            }
                        }
                    } label: {
                        row(selected.map { Text(verbatim: trackTitle($0, total: options.files.count)) }
                            ?? (quality.preparesMedia ? Text("detail.tracks.automatic") : Text("downloads.options.embedded")),
                            symbol: "chevron.up.chevron.down")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("downloads.options.audio")
                } else {
                    row(quality.preparesMedia ? Text("detail.tracks.automatic") : Text("downloads.options.embedded"))
                }
            }
            if let selected, selected.indices.count < options.files.count {
                Text("downloads.options.audioFallback")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
            }
        }
    }

    private func subtitlePicker(_ options: Options) -> some View {
        let subtitles = trackOptions(from: options.files, audio: false)
        return VStack(alignment: .leading, spacing: 8) {
            section(quality.preparesMedia ? "player.subtitles" : "downloads.options.externalSubtitles") {
                if subtitles.isEmpty {
                    row(Text("downloads.options.noSubtitles"))
                } else {
                    subtitleChoice(Text("downloads.options.allSubtitles"), selected: subtitleIDs == nil) { subtitleIDs = nil }
                    Divider().padding(.leading, 14)
                    subtitleChoice(Text("downloads.options.noSubtitles"), selected: subtitleIDs?.isEmpty == true) { subtitleIDs = [] }
                    ForEach(subtitles) { track in
                        Divider().padding(.leading, 14)
                        subtitleChoice(Text(verbatim: trackTitle(track, total: options.files.count)),
                                       selected: subtitleIDs?.contains(track.id) ?? true) {
                            var selection = subtitleIDs ?? Set(subtitles.map(\.id))
                            if selection.remove(track.id) == nil { selection.insert(track.id) }
                            subtitleIDs = selection
                        }
                        .accessibilityIdentifier("downloads.subtitle.\(track.id)")
                    }
                }
            }
            if !quality.preparesMedia {
                Text("downloads.options.originalTracks")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
            }
        }
    }

    private func subtitleChoice(_ title: Text, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            row(title, selected: selected)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func choiceLabel(_ title: Text, selected: Bool) -> some View {
        if selected { Label { title } icon: { Image(systemName: "checkmark") } }
        else { title }
    }

    private func section<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0, content: content)
                .background(.primary.opacity(0.06), in: .rect(cornerRadius: 18))
        }
    }

    private func row(_ title: Text, detail: String? = nil, selected: Bool? = nil, symbol: String? = nil) -> some View {
        HStack(spacing: 10) {
            title.multilineTextAlignment(.leading)
            Spacer(minLength: 4)
            if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
            if let symbol { Image(systemName: symbol).font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
            if let selected {
                Image(systemName: "checkmark")
                    .font(.footnote.weight(.semibold))
                    .opacity(selected ? 1 : 0)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(.primary)
        .frame(minHeight: 46)
        .padding(.horizontal, 14)
        .contentShape(Rectangle())
    }

    private func downloadButton(_ options: Options) -> some View {
        VStack(spacing: 9) {
            HStack {
                Text("downloads.options.size")
                Spacer()
                Text(estimate(quality, files: options.files)).monospacedDigit()
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 10)
            .accessibilityIdentifier("downloads.options.size")
            Button {
                let audio = trackOptions(from: options.files, audio: true).first { $0.id == audioID }
                let selected = trackOptions(from: options.files, audio: false).filter { subtitleIDs?.contains($0.id) == true }
                let requests = options.files.map { file in
                    DownloadManager.Request(item: file.item, sourceID: file.sourceID, tracks: DownloadTracks(
                        audioIndex: audio?.indices[file.item.id],
                        subtitleIndices: subtitleIDs.map { _ in Set(selected.compactMap { $0.indices[file.item.id] }) }))
                }
                onDownload(requests, options.context, quality)
            } label: {
                Label("downloads.action.download", systemImage: "arrow.down.circle")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 28)
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .accessibilityIdentifier("downloads.options.confirm")
        }
    }

    private func trackOptions(from files: [File], audio: Bool) -> [Track] {
        var tracks: [String: Track] = [:]
        var order: [String] = []
        for file in files {
            let streams = audio ? file.streams.filter { $0.type == .audio }
                : DownloadPlanner.downloadableSubtitles(in: file.streams, prepared: quality.preparesMedia)
            var occurrences: [String: Int] = [:]
            for stream in streams {
                let format = audio ? TrackDisplayFormatter.audioDisplayName(
                    for: TrackSelectionMatcher.audioTrackInfo(stream, in: file.streams))
                    : TrackDisplayFormatter.subtitleStreamDisplayName(for: stream)
                let name = stream.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let label = name.isEmpty || format.localizedCaseInsensitiveContains(name) ? format : "\(format) · \(name)"
                let key = "\(label.lowercased())|\(!audio && stream.isExternal == true)"
                let occurrence = occurrences[key, default: 0] + 1
                occurrences[key] = occurrence
                let id = "\(key)|\(occurrence)"
                if tracks[id] == nil {
                    order.append(id)
                    tracks[id] = Track(id: id, title: occurrence == 1 ? label : "\(label) · \(occurrence)")
                }
                tracks[id]?.indices[file.item.id] = stream.index
            }
        }
        return order.compactMap { tracks[$0] }
    }

    private func trackTitle(_ track: Track, total: Int) -> String {
        guard track.indices.count < total else { return track.title }
        let coverage = String(localized: "downloads.options.trackCoverage \(track.indices.count) \(total)")
        return "\(track.title) · \(coverage)"
    }

    private func loadOptions() async {
        options = nil
        errorMessage = nil
        quality = .quality(.original)
        audioID = nil
        subtitleIDs = nil
        let selection = seasonID
        do {
            let context = try manager.optionsContext(serverID: target.serverID)
            let items: [JellyfinItem]
            let explicitSource: String?
            switch target {
            case .item(let item, let sourceID):
                explicitSource = sourceID
                let current = File(item: item, sourceID: sourceID, order: context.versionOrder)
                if current.streams.isEmpty || current.facts.size == nil {
                    items = [(try? await manager.detailForOptions(itemID: item.id, context: context)) ?? item]
                } else {
                    items = [item]
                }
            case .season(let seriesID, let seasonID, _):
                explicitSource = nil
                items = try await manager.episodesForOptions(seriesID: seriesID, seasonIDs: [seasonID], context: context)
            case .series(let item, _, _):
                explicitSource = nil
                if seasons.isEmpty {
                    let fetched = try await manager.seasonsForOptions(seriesID: item.id, context: context)
                    try Task.checkCancellation()
                    seasons = fetched.filter { !$0.isVirtual }
                }
                items = try await manager.episodesForOptions(seriesID: item.id, seasonIDs: selection.map { [$0] } ?? seasons.map(\.id),
                                                              context: context)
            }
            try Task.checkCancellation()
            guard selection == seasonID else { return }
            options = Options(context: context, seasonID: selection, files: items.map {
                File(item: $0.stamped(serverID: context.serverID), sourceID: explicitSource, order: context.versionOrder)
            })
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, selection == seasonID else { return }
            errorMessage = ErrorText.user(for: error)
        }
    }
}

#endif

extension View {
    /// No-op on tvOS, where nothing downloads.
    @ViewBuilder
    func downloadRungDialog(target: Binding<DownloadTarget?>) -> some View {
        #if !os(tvOS)
        modifier(DownloadRungDialog(target: target))
        #else
        self
        #endif
    }
}

#if !os(tvOS)

/// The download control of a detail page: starts, shows progress, and offers pause, retry and removal.
struct DownloadActionButton: View {
    let item: JellyfinItem
    /// The version the page has selected, carried into the dialog (upstream #200).
    var sourceID: String? = nil
    @Binding var target: DownloadTarget?
    @Environment(\.dependencies) private var dependencies
    @State private var showsMenu = false

    var body: some View {
        if let manager = dependencies.downloadManager {
            let downloaded = dependencies.downloadStore.item(item.id)
            let state = DownloadButtonState.from(downloaded, liveProgress: manager.liveProgress[item.id])
            GlassActionButton(
                title: LocalizedStringKey(state.titleKey),
                systemImage: state.systemImage,
                progressFraction: state.progressFraction
            ) {
                switch state {
                case .available: target = .item(item, sourceID: sourceID)
                case .paused:
                    manager.resume(itemID: item.id)
                    dependencies.beginDownloadActivity()
                default: showsMenu = true
                }
            }
            .confirmationDialog("", isPresented: $showsMenu, titleVisibility: .hidden) {
                DownloadMenuActions(itemID: item.id, state: state, manager: manager)
            } message: {
                if let failure = downloaded?.manifest.failure, state == .failed { Text(failure.message) }
            }
        }
    }
}

/// The actions every place that shows a download offers for it.
/// Pause, resume or retry: what a download in progress does besides cancelling.
@MainActor
struct DownloadPrimaryAction {
    let titleKey: LocalizedStringKey
    let systemImage: String
    let perform: () -> Void

    init?(itemID: String, state: DownloadButtonState, manager: DownloadManager, dependencies: DependencyContainer) {
        switch state {
        case .queued, .downloading:
            titleKey = "downloads.action.pause"
            systemImage = "pause.circle"
            perform = { manager.request(.pause, itemIDs: [itemID]) }
        case .paused:
            titleKey = "downloads.action.resume"
            systemImage = "play.circle"
            perform = {
                manager.resume(itemID: itemID)
                dependencies.beginDownloadActivity()
            }
        case .failed:
            titleKey = "downloads.action.retry"
            systemImage = "arrow.clockwise.circle"
            perform = {
                manager.retry(itemID: itemID)
                dependencies.beginDownloadActivity()
            }
        case .available, .downloaded:
            return nil
        }
    }
}

struct DownloadMenuActions: View {
    let itemID: String
    let state: DownloadButtonState
    let manager: DownloadManager
    @Environment(\.dependencies) private var dependencies

    var body: some View {
        if let primary = DownloadPrimaryAction(itemID: itemID, state: state, manager: manager, dependencies: dependencies) {
            Button(primary.titleKey, action: primary.perform)
        }
        Button(state == .downloaded ? "downloads.action.remove" : "downloads.action.cancel", role: .destructive) {
            manager.request(.cancel, itemIDs: [itemID])
        }
    }
}
#endif
