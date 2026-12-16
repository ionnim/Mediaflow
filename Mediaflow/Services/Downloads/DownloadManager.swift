import Foundation
import Observation

enum DownloadEnqueueError: LocalizedError, Equatable {
    case noSpace
    case noServer
    case noSource
    case notAllowed

    var errorDescription: String? {
        switch self {
        case .noSpace:
            String(localized: "downloads.error.noSpace", defaultValue: "Not enough free space for this download.")
        case .noServer, .noSource:
            String(localized: "downloads.error.server", defaultValue: "The server could not provide this download.")
        case .notAllowed:
            String(localized: "downloads.error.notAllowed", defaultValue: "This server does not allow downloads for this user.")
        }
    }
}

enum DownloadEvent: Sendable {
    case progress(DownloadTaskTag, written: Int64, expected: Int64)
    case finished(DownloadTaskTag, status: Int, movedTo: URL?)
    case failed(DownloadTaskTag, resumeData: Data?, cancelled: Bool, diskFull: Bool = false)
    /// iOS cancelled the task itself (the app was force-quit, background refresh turned off, the
    /// system short on resources): an interruption, not the viewer's cancel.
    case interrupted(DownloadTaskTag, resumeData: Data?)
}

extension DownloadBackend {
    var hasServer: Bool { baseURL != nil }
    var canDownloadMedia: Bool { true }

    func preparedPlaybackInfo(itemID: String, profile: [String: Any], mediaSourceID: String,
                              audioStreamIndex: Int?) async throws -> PlaybackInfoResponse {
        try await playbackInfo(itemID: itemID, profile: profile, mediaSourceID: mediaSourceID, audioStreamIndex: audioStreamIndex)
    }

    func seriesSeasons(seriesID: String) async throws -> [JellyfinItem] { throw DownloadEnqueueError.noSource }
}

/// Foreground API the manager needs; production is `JellyfinDownloadBackend`.
@MainActor
protocol DownloadBackend: AnyObject {
    /// nil until credentials may go there (see `JellyfinClient.verifiedBaseURL`).
    var baseURL: URL? { get }
    /// A server is configured at all, proved or not yet.
    var hasServer: Bool { get }
    var authorization: String { get }
    var userID: String { get }
    var preferredAudioLanguage: String? { get }
    var versionOrder: VersionOrder { get }
    var allowsCellular: Bool { get }
    /// False for a user whose policy forbids video transcoding: every rung downloads the original (upstream #202).
    var canTranscodeVideo: Bool { get }
    var canDownloadMedia: Bool { get }
    func playbackInfo(itemID: String, profile: [String: Any], mediaSourceID: String?, audioStreamIndex: Int?) async throws -> PlaybackInfoResponse
    func preparedPlaybackInfo(itemID: String, profile: [String: Any], mediaSourceID: String, audioStreamIndex: Int?) async throws -> PlaybackInfoResponse
    func itemDetail(itemID: String) async throws -> JellyfinItem
    func seasonEpisodes(seriesID: String, seasonID: String) async throws -> [JellyfinItem]
    func seriesSeasons(seriesID: String) async throws -> [JellyfinItem]
    func subtitleURL(itemID: String, mediaSourceID: String, stream: MediaStream) -> URL?
    func artworkURLs(for item: JellyfinItem) -> [DownloadArtwork: URL]
    func fetch(_ request: URLRequest) async throws -> Data
    func availableCapacity() -> Int64?
    func stopEncoding(playSessionID: String) async
    /// Seconds of media in a finished file, nil when it cannot be read.
    func mediaDuration(of url: URL) async -> Double?
}

/// The background session; production is `DownloadSessionDelegate`'s session.
@MainActor
protocol DownloadTransport: AnyObject {
    @discardableResult
    func start(request: URLRequest, resumeData: Data?, tag: DownloadTaskTag, allowsCellular: Bool) -> Int
    func cancel(tag: DownloadTaskTag, producingResumeData: Bool) async -> Data?
    func liveTags() async -> Set<DownloadTaskTag>
    func cancelAll(where matches: @escaping @Sendable (DownloadTaskTag) -> Bool) async
}

/// Queue and lifecycle of the downloads (upstream #81). The store is the truth; this class only moves
/// manifests between states and keeps the background session busy within the scheduler's limits.
@MainActor @Observable
final class DownloadManager {
    private let store: DownloadStore
    @ObservationIgnored private let backend: any DownloadBackend
    @ObservationIgnored private let transport: any DownloadTransport
    /// The backend of another server in a combined Home, by server id (upstream #202); nil for the
    /// active server and for a server that takes no part right now.
    @ObservationIgnored private let secondaryBackend: (String) -> (any DownloadBackend)?
    /// Item IDs are shared across users. A switch must not expose another user's live progress.
    private var progressByProfile: [ProfileKey: [String: Double]] = [:]
    var liveProgress: [String: Double] {
        guard let profile = store.activeProfile else { return [:] }
        return progressByProfile[profile] ?? [:]
    }

    init(store: DownloadStore, backend: any DownloadBackend, transport: any DownloadTransport,
         secondaryBackend: @escaping (String) -> (any DownloadBackend)? = { _ in nil }) {
        self.store = store
        self.backend = backend
        self.transport = transport
        self.secondaryBackend = secondaryBackend
    }

    // MARK: Enqueue

    struct OptionsContext {
        let profile: ProfileKey
        let serverID: String
        let userID: String
        let versionOrder: VersionOrder
        let canTranscodeVideo: Bool
    }

    struct Request {
        let item: JellyfinItem
        var sourceID: String?
        var tracks = DownloadTracks()
    }

    func optionsContext(serverID: String?) throws -> OptionsContext {
        guard let profile = store.activeProfile else { throw DownloadEnqueueError.noServer }
        let origin = try homeBackend(serverID: serverID)
        let backend = origin?.backend ?? self.backend
        guard backend.hasServer else { throw DownloadEnqueueError.noServer }
        guard backend.canDownloadMedia else { throw DownloadEnqueueError.notAllowed }
        return OptionsContext(profile: profile, serverID: origin?.serverID ?? profile.serverID, userID: backend.userID,
                              versionOrder: backend.versionOrder, canTranscodeVideo: backend.canTranscodeVideo)
    }

    func detailForOptions(itemID: String, context: OptionsContext) async throws -> JellyfinItem {
        let backend = try optionsBackend(context)
        let item = try await backend.itemDetail(itemID: itemID)
        _ = try optionsBackend(context)
        return item.stamped(serverID: context.serverID)
    }

    func seasonsForOptions(seriesID: String, context: OptionsContext) async throws -> [JellyfinItem] {
        let backend = try optionsBackend(context)
        let seasons = try await backend.seriesSeasons(seriesID: seriesID)
        _ = try optionsBackend(context)
        return seasons
    }

    func episodesForOptions(seriesID: String, seasonIDs: [String], context: OptionsContext) async throws -> [JellyfinItem] {
        var items: [JellyfinItem] = []
        var seen: Set<String> = []
        for seasonID in seasonIDs {
            let backend = try optionsBackend(context)
            let episodes = try await backend.seasonEpisodes(seriesID: seriesID, seasonID: seasonID)
            _ = try optionsBackend(context)
            items += episodes.filter { !$0.isVirtual && store.item($0.id) == nil && seen.insert($0.id).inserted }
                .map { $0.stamped(serverID: context.serverID) }
        }
        return items
    }

    private func optionsBackend(_ context: OptionsContext) throws -> any DownloadBackend {
        try Task.checkCancellation()
        guard store.activeProfile == context.profile else { throw CancellationError() }
        let backend = try homeBackend(serverID: context.serverID)?.backend ?? self.backend
        guard context.userID == backend.userID else { throw CancellationError() }
        return backend
    }

    func enqueue(_ requests: [Request], quality: StreamingQuality, processTracks: Bool, context: OptionsContext,
                 onQueued: () -> Void) async throws {
        try await enqueueBatch(requests) { request in
            _ = try optionsBackend(context)
            try await enqueue(item: request.item, quality: quality, mediaSourceID: request.sourceID,
                              tracks: request.tracks, processTracks: processTracks, onQueued: onQueued)
        }
    }

    /// `mediaSourceID` is the version to download; nil takes the one the detail page shows by
    /// default, not whichever the server lists first (upstream #200).
    func enqueue(item: JellyfinItem, quality requested: StreamingQuality, mediaSourceID: String? = nil,
                 tracks: DownloadTracks = .init(), processTracks: Bool = false, onQueued: () -> Void = {}) async throws {
        guard store.item(item.id) == nil else { return }
        // An item of another server in a combined Home is fetched from that server, as its user.
        let origin = try homeBackend(serverID: item.serverID)
        let backend = origin?.backend ?? self.backend
        let quality = backend.canTranscodeVideo ? requested : .original
        guard let profile = store.activeProfile, backend.hasServer else { throw DownloadEnqueueError.noServer }
        // Reduced-quality offline files use a playback URL, outside Jellyfin's file-download gate.
        guard backend.canDownloadMedia else { throw DownloadEnqueueError.notAllowed }
        guard !processTracks || backend.canTranscodeVideo else { throw DownloadEnqueueError.notAllowed }

        let userID = backend.userID
        func sameAccount() -> Bool { !Task.isCancelled && store.activeProfile == profile && backend.userID == userID }
        let versionID = mediaSourceID ?? VersionSelection(order: backend.versionOrder).preferredSourceID(for: item)
        let deviceProfile = DirectPlayProfile.downloadProfile(maxStreamingBitrate: quality.maxStreamingBitrate)
        let probe = try await backend.playbackInfo(itemID: item.id, profile: deviceProfile,
                                                   mediaSourceID: versionID, audioStreamIndex: nil)
        guard sameAccount() else { return }
        guard let first = probe.mediaSources.first(where: { $0.id == versionID }) ?? probe.mediaSources.first else { throw DownloadEnqueueError.noSource }
        let streams = first.mediaStreams ?? []
        if tracks.audioIndex != nil || tracks.subtitleIndices?.isEmpty == false {
            guard versionID == nil || first.id == versionID else { throw DownloadEnqueueError.noSource }
        }
        if let audio = tracks.audioIndex, !streams.contains(where: { $0.type == .audio && $0.index == audio }) {
            throw DownloadEnqueueError.noSource
        }
        if let indices = tracks.subtitleIndices {
            let available = DownloadPlanner.downloadableSubtitles(in: streams, prepared: processTracks || quality.bites(sourceBitrate: first.bitrate))
            guard indices.isSubset(of: available.map(\.index)) else { throw DownloadEnqueueError.noSource }
        }
        let audio = tracks.audioIndex ?? DownloadPlanner.audioStreamIndex(preferredLanguage: backend.preferredAudioLanguage, streams: streams)
        // Ask again pinned to the audio track when a transcode is going to happen: Jellyfin only
        // applies AudioStreamIndex when the request names the source (MediaInfoHelper), and the
        // pinned body already carries MediaSourceId and SubtitleStreamIndex -1 (no burn-in).
        let info: PlaybackInfoResponse
        if processTracks {
            info = try await backend.preparedPlaybackInfo(itemID: item.id, profile: deviceProfile,
                                                          mediaSourceID: first.id, audioStreamIndex: audio)
        } else if quality.bites(sourceBitrate: first.bitrate) {
            info = try await backend.playbackInfo(itemID: item.id, profile: deviceProfile, mediaSourceID: first.id, audioStreamIndex: audio)
        } else {
            info = probe
        }
        guard sameAccount() else { return }
        let selectedSource = info.mediaSources.first { $0.id == first.id }
        guard let source = selectedSource ?? (processTracks ? nil : info.mediaSources.first) else { throw DownloadEnqueueError.noSource }

        let detail = (try? await backend.itemDetail(itemID: item.id)) ?? item
        guard sameAccount() else { return }
        // Read after the PlaybackInfo round trip, which waited for a LAN address to prove itself;
        // read before it, a download tapped in the first moments after launch had no server yet
        // (audit review R-ROUTE-6).
        guard let baseURL = backend.baseURL else { throw DownloadEnqueueError.noServer }
        let plan = DownloadPlanner.plan(itemID: item.id, source: source, quality: quality, runtimeTicks: detail.runTimeTicks,
                                        audioStreamIndex: audio, baseURL: baseURL,
                                        subtitleIndices: tracks.subtitleIndices, processTracks: processTracks)
        guard !processTracks || plan.route == .transcode else { throw DownloadEnqueueError.noSource }

        var series: JellyfinItem?
        var season: JellyfinItem?
        if let seriesID = detail.seriesId { series = try? await backend.itemDetail(itemID: seriesID) }
        guard sameAccount() else { return }
        if let seasonID = detail.seasonId { season = try? await backend.itemDetail(itemID: seasonID) }

        var manifest = DownloadManifest(itemID: item.id, seriesID: detail.seriesId, seasonID: detail.seasonId, quality: quality,
                                        route: plan.route, mediaSourceID: source.id,
                                        audioStreamIndex: plan.route == .transcode ? audio : nil,
                                        playSessionID: info.playSessionId, state: .queued, createdAt: Date())
        manifest.downloadID = UUID()
        manifest.expectedBytes = plan.expectedBytes
        manifest.transcodeURL = plan.route == .transcode ? plan.url.absoluteString : nil
        manifest.versionID = versionID == nil ? nil : source.id
        manifest.originServerID = origin?.serverID
        manifest.originUserID = origin == nil ? nil : userID
        manifest.progress.positionTicks = detail.userData?.playbackPositionTicks ?? 0
        manifest.progress.played = detail.userData?.played ?? false
        manifest.progress.lastPlayed = JellyfinDate.parse(detail.userData?.lastPlayedDate)
        manifest.runtimeTicks = detail.runTimeTicks
        // Checked again after the awaits above: a second tap, or a season overlapping a single
        // episode, must not create the item twice and start a second task on the same file.
        guard store.item(item.id) == nil, sameAccount() else { return }
        let reserved = Self.reservedBytes(store.items.values.map(\.manifest), liveProgress: liveProgress)
        if DownloadPlanner.refusesForSpace(estimate: plan.expectedBytes,
                                           available: backend.availableCapacity().map { $0 - reserved }) {
            throw DownloadEnqueueError.noSpace
        }
        let created = try store.create(manifest, snapshot: DownloadSnapshot(item: detail, series: series, season: season, source: plan.localSource))
        onQueued()

        guard let tag = tag(for: created) else { return }
        await fetchSidecars(plan: plan, item: created, tag: tag, backend: backend)
        guard sameAccount(), self.manifest(for: tag) != nil else { return }
        await fetchArtwork(for: detail, into: created.directory, tag: tag, backend: backend)
        if sameAccount() { pumpQueue() }
    }

    /// Bytes still to come for what is queued, running or paused. What a running download already
    /// wrote is out of the free space `availableCapacity` reports, so it is not counted twice
    /// (ASD-202). `receivedBytes` only moves when a file lands, the live fraction is what shows.
    static func reservedBytes(_ manifests: [DownloadManifest], liveProgress: [String: Double]) -> Int64 {
        manifests
            .filter { [.queued, .downloading, .paused].contains($0.state) }
            .reduce(Int64(0)) { sum, manifest in
                let expected = manifest.expectedBytes ?? 0
                let written = manifest.state == .downloading ? Int64((liveProgress[manifest.itemID] ?? 0) * Double(expected)) : 0
                return sum + max(expected - max(manifest.receivedBytes, written), 0)
            }
    }

    /// One episode the server refuses does not cost the rest of the season; running out of space does,
    /// since every episode after it would be refused the same way. The first error is still reported.
    func enqueueSeason(seriesID: String, seasonID: String, serverID: String? = nil, quality: StreamingQuality) async throws {
        let backend = try homeBackend(serverID: serverID)?.backend ?? self.backend
        guard backend.canDownloadMedia else { throw DownloadEnqueueError.notAllowed }
        guard let profile = store.activeProfile else { throw DownloadEnqueueError.noServer }
        let episodes = try await backend.seasonEpisodes(seriesID: seriesID, seasonID: seasonID)
        try await enqueueBatch(episodes) { episode in
            guard store.activeProfile == profile else { throw CancellationError() }
            try await enqueue(item: episode, quality: quality)
        }
    }

    private func enqueueBatch<Item>(_ items: [Item], enqueue: (Item) async throws -> Void) async throws {
        var firstError: Error?
        for item in items {
            do {
                try await enqueue(item)
            } catch is CancellationError {
                return
            } catch DownloadEnqueueError.noSpace {
                throw DownloadEnqueueError.noSpace
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
    }

    // MARK: Control

    nonisolated enum Action: Sendable { case pause, cancel, restart }

    /// Resolve the entire selection at the tap, before any Task or await can change the profile.
    func request(_ action: Action, itemIDs: [String]) {
        let tags = tags(for: itemIDs)
        Task { await perform(action, tags: tags) }
    }

    private func tags(for itemIDs: [String]) -> [DownloadTaskTag] {
        itemIDs.compactMap { id in
            guard let item = store.item(id) else { return nil }
            return tag(for: item)
        }
    }

    func pause(itemID: String) async { await pause(itemIDs: [itemID]) }

    func pause(itemIDs: [String]) async {
        await perform(.pause, tags: tags(for: itemIDs))
    }

    func cancel(itemID: String) async { await cancel(itemIDs: [itemID]) }

    func cancel(itemIDs: [String]) async {
        await perform(.cancel, tags: tags(for: itemIDs))
    }

    /// A pause or cancel can outlive a profile switch or a new download of the same movie.
    /// Mutate the tagged copy only. Pump once so a batch cannot start its own queued episodes.
    private func perform(_ action: Action, tags: [DownloadTaskTag]) async {
        for tag in tags {
            guard let before = manifest(for: tag) else { continue }
            if action != .cancel && before.state != .downloading && before.state != .queued { continue }
            // Removing a completed season must not enumerate both URLSessions per episode.
            let data: Data?
            if before.state == .downloading {
                let resume = action != .cancel && before.route == .original
                data = await transport.cancel(tag: tag, producingResumeData: resume)
            } else {
                data = nil
            }
            guard let current = manifest(for: tag) else { continue }

            if action == .cancel {
                // JellyfinDownloadBackend looks up the current credentials at call time.
                if isActive(tag), current.route == .transcode, current.state != .complete,
                   current.state != .missingOnServer, let session = current.playSessionID {
                    await backend(for: current)?.stopEncoding(playSessionID: session)
                    guard manifest(for: tag) != nil else { continue }
                }
                store.delete([.init(serverID: tag.serverID, userID: tag.userID, itemID: tag.itemID)])
            } else {
                guard current.state == .downloading || current.state == .queued else { continue }
                if let data { try? data.write(to: resumeURL(tag)) }
                try? store.updateManifest(serverID: tag.serverID, userID: tag.userID, itemID: tag.itemID) {
                    $0.transition(to: action == .pause ? .paused : .queued)
                }
            }
            clearProgress(tag)
        }
        if let first = tags.first, isActive(first) { pumpQueue() }
    }

    func resume(itemID: String) {
        try? store.update(itemID: itemID) { $0.transition(to: .queued) }
        pumpQueue()
    }

    func retry(itemID: String) {
        guard let item = store.item(itemID), let tag = tag(for: item), item.manifest.state == .failed else { return }
        let manifest = item.manifest
        // A transcode URL the server answered with 4xx is dead: asking for it again fails the same
        // way, so Retry asks PlaybackInfo for a fresh one first (ASD-208).
        guard manifest.route == .transcode, manifest.failure == .notAllowed || manifest.failure == .server else {
            resume(itemID: itemID)
            return
        }
        Task {
            guard isActive(tag), self.manifest(for: tag)?.state == .failed else { return }
            await refreshTranscode(itemID: itemID)
            if isActive(tag), self.manifest(for: tag)?.state == .failed { resume(itemID: itemID) }
        }
    }

    /// Rewrites the stored transcode URL and play session from a new PlaybackInfo answer. A failed
    /// ask leaves the old values, so Retry still tries once.
    func refreshTranscode(itemID: String) async {
        guard let item = store.item(itemID), item.manifest.route == .transcode,
              let backend = backend(for: item.manifest), backend.canDownloadMedia, let baseURL = backend.baseURL,
              let profile = store.activeProfile else { return }
        let manifest = item.manifest
        guard let info = try? await backend.preparedPlaybackInfo(
                  itemID: itemID, profile: DirectPlayProfile.downloadProfile(maxStreamingBitrate: manifest.quality.maxStreamingBitrate),
                  mediaSourceID: manifest.mediaSourceID, audioStreamIndex: manifest.audioStreamIndex),
              let source = info.mediaSources.first(where: { $0.id == manifest.mediaSourceID }) ?? info.mediaSources.first
        else { return }
        let plan = DownloadPlanner.plan(itemID: itemID, source: source, quality: manifest.quality, runtimeTicks: manifest.runtimeTicks,
                                        audioStreamIndex: manifest.audioStreamIndex, baseURL: baseURL,
                                        processTracks: true)
        guard plan.route == .transcode, store.activeProfile == profile,
              store.item(itemID)?.manifest == manifest else { return }
        let session = info.playSessionId
        try? store.update(itemID: itemID) {
            $0.transcodeURL = plan.url.absoluteString
            $0.playSessionID = session ?? $0.playSessionID
        }
    }

    /// A server of a combined Home joined, came back or moved: what waited for it can start.
    func serversChanged() {
        pumpQueue()
    }

    /// Stops every task a server, or one profile on it, still runs: a purge of a profile that is not
    /// the active one has nothing in `items` to walk, and its tasks would keep downloading.
    func cancelTasks(serverID: String?, userID: String?) async {
        for profile in progressByProfile.keys where (serverID == nil || profile.serverID == serverID)
            && (userID == nil || profile.userID == userID) {
            progressByProfile[profile] = nil
        }
        await transport.cancelAll { tag in
            (serverID == nil || tag.serverID == serverID) && (userID == nil || tag.userID == userID)
        }
    }

    func cancelTasks(of stored: [DownloadStore.StoredItem]) async {
        guard !stored.isEmpty else { return }
        let keys = Set(stored)
        for item in stored {
            progressByProfile[ProfileKey(serverID: item.serverID, userID: item.userID)]?[item.itemID] = nil
        }
        await transport.cancelAll { tag in
            keys.contains(DownloadStore.StoredItem(serverID: tag.serverID, userID: tag.userID, itemID: tag.itemID))
        }
    }

    /// Relaunch: a manifest still `downloading` without a live task finished while the app was gone
    /// (its file is there) or is an orphan (back to the queue); one with a live task keeps it, so the
    /// same file is never fetched twice.
    func reattach() async {
        guard let profile = store.activeProfile else { return }
        let tags = runningTags()
        let live = await transport.liveTags()
        for tag in tags where !live.contains(tag) {
            guard isActive(tag), manifest(for: tag)?.state == .downloading else { continue }
            if let file = store.mediaFile(for: tag) {
                await finish(tag, file: file)
            } else {
                try? store.update(itemID: tag.itemID) { $0.transition(to: .queued) }
            }
        }
        if store.activeProfile == profile { pumpQueue() }
    }

    private func runningTags() -> [DownloadTaskTag] {
        store.items.values.compactMap { $0.manifest.state == .downloading ? tag(for: $0) : nil }
    }

    /// A task keeps the network access it was created with. Queue it again under the new policy.
    func applyNetworkPolicy() async {
        await perform(.restart, tags: runningTags())
    }

    // MARK: Events

    /// Resolves each event against its profile and download generation. iOS delivers a
    /// finished download after relaunching the app in the background, where no scene exists and no
    /// profile is active, and a tag can belong to a profile that is not the active one.
    func handle(event: DownloadEvent) async {
        switch event {
        case let .progress(tag, written, expected):
            guard isActive(tag), let profile = store.activeProfile, let manifest = manifest(for: tag),
                  manifest.state == .downloading else { return }
            let total = expected > 0 ? expected : (manifest.expectedBytes ?? 0)
            progressByProfile[profile, default: [:]][tag.itemID] = total > 0 ? min(Double(written) / Double(total), 0.99) : nil
        case let .finished(tag, status, movedTo):
            // A background delivery can precede access to this profile's manifest.
            // Leave the file for reattach() unless a newer generation is confirmed.
            guard let current = currentManifest(for: tag) else { return }
            guard current.downloadID == tag.downloadID else {
                let directory = store.paths.itemDirectory(serverID: tag.serverID, userID: tag.userID, itemID: tag.itemID)
                if let movedTo, movedTo == directory.appendingPathComponent(tag.mediaFileName),
                   current.mediaFileName != tag.mediaFileName {
                    try? FileManager.default.removeItem(at: movedTo)
                }
                return
            }
            clearProgress(tag)
            if let failure = DownloadPlanner.failure(forStatus: status) {
                if let movedTo { try? FileManager.default.removeItem(at: movedTo) }
                // Resume data carries the old request, header included: after any HTTP answer it is
                // worth nothing and would replay a dead token forever.
                try? FileManager.default.removeItem(at: resumeURL(tag))
                try? store.updateManifest(serverID: tag.serverID, userID: tag.userID, itemID: tag.itemID) {
                    $0.failure = failure
                    $0.transition(to: .failed)
                }
            } else if let movedTo {
                await finish(tag, file: movedTo)
            } else {
                // A 2xx whose file could not be moved: no task is left to finish it (ASD-207).
                try? FileManager.default.removeItem(at: resumeURL(tag))
                try? store.updateManifest(serverID: tag.serverID, userID: tag.userID, itemID: tag.itemID) {
                    $0.failure = .server
                    $0.transition(to: .failed)
                }
            }
            if isActive(tag) { pumpQueue() }
        case let .interrupted(tag, data):
            guard let manifest = manifest(for: tag) else { return }
            clearProgress(tag)
            if manifest.route == .original, let data { try? data.write(to: resumeURL(tag)) }
            // Back into the queue, so it continues on its own (from the resume data where there is
            // one) instead of waiting for a retry the viewer never asked to need.
            try? store.updateManifest(serverID: tag.serverID, userID: tag.userID, itemID: tag.itemID) {
                $0.transition(to: .queued)
            }
            if isActive(tag) { pumpQueue() }
        case let .failed(tag, data, cancelled, diskFull):
            guard !cancelled, let manifest = manifest(for: tag) else { return }
            clearProgress(tag)
            if manifest.route == .original, let data { try? data.write(to: resumeURL(tag)) }
            try? store.updateManifest(serverID: tag.serverID, userID: tag.userID, itemID: tag.itemID) {
                $0.failure = diskFull ? .noSpace : .network
                $0.transition(to: .failed)
            }
            if isActive(tag) { pumpQueue() }
        }
    }

    /// A file arrived. A transcode has no length to check against, so a stream that ended early
    /// (ffmpeg died) would look whole; its duration is compared with the runtime instead.
    private func finish(_ tag: DownloadTaskTag, file: URL) async {
        guard let manifest = manifest(for: tag) else { return }
        if manifest.route == .transcode, let runtime = manifest.runtimeTicks {
            let duration = await backend.mediaDuration(of: file)
            guard self.manifest(for: tag) != nil else { return }
            if let duration, Self.isTruncated(duration: duration, runtimeTicks: runtime) {
                try? FileManager.default.removeItem(at: file)
                try? store.updateManifest(serverID: tag.serverID, userID: tag.userID, itemID: tag.itemID) {
                    $0.failure = .server
                    $0.transition(to: .failed)
                }
                return
            }
        }
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        try? FileManager.default.removeItem(at: resumeURL(tag))
        try? store.updateManifest(serverID: tag.serverID, userID: tag.userID, itemID: tag.itemID) {
            $0.mediaFileName = file.lastPathComponent
            $0.receivedBytes = size ?? 0
            $0.complete()
        }
    }

    /// More than a minute or five percent short of the runtime, whichever is larger.
    static func isTruncated(duration: Double, runtimeTicks: Int64) -> Bool {
        let runtime = Double(runtimeTicks) / 10_000_000
        guard runtime > 0 else { return false }
        return duration < runtime - max(60, runtime * 0.05)
    }

    // MARK: Private

    /// A download from a server that takes no part right now (muted, left the Home, not loaded yet
    /// after a launch) waits in the queue without taking a slot.
    private func pumpQueue() {
        let all = Array(store.items.values.map(\.manifest))
        let ready = all.filter { manifest in
            guard manifest.state == .queued, let backend = backend(for: manifest) else { return false }
            guard backend.canDownloadMedia else {
                markDownloadDenied(itemID: manifest.itemID)
                return false
            }
            return true
        }
        let ids = DownloadScheduler.toStart(queued: ready,
                                            running: all.filter { $0.state == .downloading })
        for id in ids { start(itemID: id) }
    }

    private func start(itemID: String) {
        guard let item = store.item(itemID), item.manifest.state == .queued else { return }
        guard let backend = backend(for: item.manifest) else {
            // Its server left the Home since the queue picked it: back to waiting, not stuck as running.
            try? store.update(itemID: itemID) { $0.transition(to: .queued) }
            return
        }
        guard backend.canDownloadMedia else {
            markDownloadDenied(itemID: itemID)
            return
        }
        guard let baseURL = backend.baseURL, let tag = tag(for: item) else { return }
        let url: URL
        switch item.manifest.route {
        case .original:
            url = DownloadPlanner.originalURL(itemID: item.manifest.versionID ?? itemID, baseURL: baseURL)
        case .transcode:
            // Rebuilt from the stored PlaySession: a running encode serves no ranges, so an
            // interrupted transcode always starts over. PlaybackInfo is asked again when Retry
            // follows a 4xx or 5xx answer (see retry).
            guard let relative = item.manifest.transcodeURL, let built = URL(string: relative, relativeTo: baseURL)?.absoluteURL else { return }
            url = built
        }
        // A task without a persisted running state cannot be cancelled or reattached.
        // Keep its resume data intact if the volume is full or unavailable.
        do {
            try store.update(itemID: itemID) { $0.transition(to: .downloading) }
        } catch {
            return
        }
        // Consumed once: a resumed task keeps the request it was created with, so resume data
        // must never be replayed after it has been tried.
        let data = item.manifest.route == .original ? (try? Data(contentsOf: resumeURL(tag))) : nil
        try? FileManager.default.removeItem(at: resumeURL(tag))
        transport.start(request: DownloadPlanner.authorizedRequest(url: url, authorization: backend.authorization),
                        resumeData: data, tag: tag, allowsCellular: backend.allowsCellular)
    }

    private func markDownloadDenied(itemID: String) {
        try? store.update(itemID: itemID) {
            $0.transition(to: .failed)
            $0.failure = .notAllowed
        }
    }

    /// The backend of a download's server, as the user it was fetched as: one that signed in as
    /// someone else since would resume it under their token, so it waits instead.
    private func backend(for manifest: DownloadManifest) -> (any DownloadBackend)? {
        guard let origin = manifest.originServerID else { return backend }
        guard let found = secondaryBackend(origin), manifest.originUserID == nil || found.userID == manifest.originUserID else { return nil }
        return found
    }

    /// Nil for the active server's items; throws for an item of a server that takes no part right
    /// now, which the active server would only answer with someone else's item or none.
    private func homeBackend(serverID: String?) throws -> (serverID: String, backend: any DownloadBackend)? {
        guard let serverID, serverID != store.activeProfile?.serverID else { return nil }
        guard let found = secondaryBackend(serverID) else { throw DownloadEnqueueError.noServer }
        return (serverID, found)
    }

    private func tag(for item: DownloadedItem) -> DownloadTaskTag? {
        guard let profile = store.activeProfile else { return nil }
        let ext = item.manifest.route == .transcode ? "mp4" : (item.snapshot.source.container.flatMap { $0.split(separator: ",").first.map(String.init) } ?? "mkv")
        return DownloadTaskTag(serverID: profile.serverID, userID: profile.userID, itemID: item.id,
                               fileExtension: ext == "matroska" ? "mkv" : ext, downloadID: item.manifest.downloadID)
    }

    private func currentManifest(for tag: DownloadTaskTag) -> DownloadManifest? {
        let cached = isActive(tag) ? store.item(tag.itemID)?.manifest : nil
        return cached ?? store.manifest(serverID: tag.serverID, userID: tag.userID, itemID: tag.itemID)
    }

    private func manifest(for tag: DownloadTaskTag) -> DownloadManifest? {
        guard let current = currentManifest(for: tag), current.downloadID == tag.downloadID else { return nil }
        return current
    }

    private func clearProgress(_ tag: DownloadTaskTag) {
        progressByProfile[ProfileKey(serverID: tag.serverID, userID: tag.userID)]?[tag.itemID] = nil
    }

    private func resumeURL(_ tag: DownloadTaskTag) -> URL {
        store.paths.itemDirectory(serverID: tag.serverID, userID: tag.userID, itemID: tag.itemID)
            .appendingPathComponent("resume.data")
    }

    private func isActive(_ tag: DownloadTaskTag) -> Bool {
        store.activeProfile?.serverID == tag.serverID && store.activeProfile?.userID == tag.userID
    }

    private func fetchSidecars(plan: DownloadPlanner.Plan, item: DownloadedItem, tag: DownloadTaskTag, backend: any DownloadBackend) async {
        var files: [Int: String] = [:]
        let userID = backend.userID
        for stream in plan.sidecarStreams {
            guard isActive(tag), backend.userID == userID else { break }
            guard let url = backend.subtitleURL(itemID: item.id, mediaSourceID: item.manifest.mediaSourceID, stream: stream),
                  let data = try? await backend.fetch(DownloadPlanner.authorizedRequest(url: url, authorization: backend.authorization)) else { continue }
            guard manifest(for: tag) != nil else { return }
            let name = "sub-\(stream.index).\(url.pathExtension.isEmpty ? "srt" : url.pathExtension)"
            guard (try? data.write(to: item.directory.appendingPathComponent(name), options: .atomic)) != nil else { continue }
            files[stream.index] = name
        }
        // By path: the active profile may be another one after the fetches (audit SHELL-203).
        guard !files.isEmpty, manifest(for: tag) != nil else { return }
        try? store.updateManifest(serverID: tag.serverID, userID: tag.userID, itemID: item.id) { $0.subtitleFiles = files }
    }

    private func fetchArtwork(for item: JellyfinItem, into directory: URL, tag: DownloadTaskTag, backend: any DownloadBackend) async {
        let userID = backend.userID
        for (kind, url) in backend.artworkURLs(for: item) {
            guard isActive(tag), backend.userID == userID else { return }
            guard let data = try? await backend.fetch(DownloadPlanner.authorizedRequest(url: url, authorization: backend.authorization)) else { continue }
            guard manifest(for: tag) != nil else { return }
            try? data.write(to: directory.appendingPathComponent(kind.fileName), options: .atomic)
        }
    }
}
