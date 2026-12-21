#if !os(tvOS)
import CoreSpotlight
import Foundation
import Observation

extension JellyfinUser {
    /// Spotlight is visible outside the app. A missing policy is not proof of unrestricted access.
    /// A folder-only account may opt in for its current set of libraries, never for future grants.
    var spotlightFolders: [String]? {
        guard let policy, policy.isDisabled != true,
              policy.maxParentalRating == nil, policy.maxParentalSubRating == nil,
              (policy.accessSchedules ?? []).isEmpty, (policy.blockedMediaFolders ?? []).isEmpty,
              (policy.blockedTags ?? []).isEmpty,
              (policy.allowedTags ?? []).isEmpty, (policy.blockUnratedItems ?? []).isEmpty else { return nil }
        if policy.enableAllFolders == true { return ["*"] }
        guard policy.enableAllFolders == false, let folders = policy.enabledFolders, !folders.isEmpty else { return nil }
        return folders.sorted()
    }
}

@Observable
final class SpotlightLibrary {
    struct Grant: Codable, Equatable {
        let id: UUID
        let folders: [String]
    }

    @MainActor struct Source {
        let profile: ProfileRef
        let grant: Grant
        let isCurrent: () -> Bool
        let user: () async throws -> JellyfinUser
        let page: (ItemQuery) async throws -> SpotlightCatalog.Page
        var directory: (() async -> PersonDirectory?)?
        var poster: ((SpotlightPoster) async throws -> Data?)?
        var plugin: SpotlightServer?
        var serverName: String?
    }

    struct IndexSource: Identifiable, Equatable {
        enum Provider: Equatable {
            case checking, jellyfin, plugin(version: String?)
        }

        let id: UUID
        let serverName: String?
        var provider = Provider.checking
    }

    enum Status: Hashable {
        case off, waiting, updating, ready(Int), failed, cleanupFailed
    }

    enum Refresh {
        case ifNeeded, foreground, scheduled, manual
    }

    nonisolated struct Statistics: Equatable, Sendable {
        var movies = 0, series = 0, actors = 0
        var posters = 0, photos = 0
        var availablePosters = 0, availablePhotos = 0
        var posterBytes = 0, photoBytes = 0, textBytes = 0
        var unmeasuredPosters = 0, unmeasuredPhotos = 0
        var mergedActors = 0, avoidedDownloads = 0

        var count: Int { movies + series + actors }
        var totalBytes: Int { textBytes + posterBytes + photoBytes }

        mutating func record(_ entry: SpotlightCatalog.Entry) {
            switch entry.route.kind {
            case .movie: movies += 1
            case .series: series += 1
            case .person: actors += 1
            }
            mergedActors += entry.mergedActors
            avoidedDownloads += entry.duplicatePhotos
            textBytes += entry.textBytes
            guard entry.posterTag != nil else { return }
            if entry.route.kind == .person { availablePhotos += 1 } else { availablePosters += 1 }
            if entry.keepPoster { countImage(entry, size: entry.retainedBytes, sign: 1) }
        }

        mutating func wroteImage(_ entry: SpotlightCatalog.Entry) {
            guard let image = entry.thumbnail else { return }
            if entry.reusedThumbnail { avoidedDownloads += 1 }
            if entry.keepPoster { countImage(entry, size: entry.retainedBytes, sign: -1) }
            countImage(entry, size: image.count, sign: 1)
        }

        private mutating func countImage(_ entry: SpotlightCatalog.Entry, size: Int?, sign: Int) {
            // Count a bilingual poster once, but both JPEG payloads in the byte estimate.
            if entry.route.kind == .person {
                photos += sign
                if let size { photoBytes += sign * size } else { unmeasuredPhotos += sign }
            } else {
                posters += sign
                if let size { posterBytes += sign * size * (entry.hasOriginal ? 2 : 1) }
                else { unmeasuredPosters += sign }
            }
        }
    }

    private static let consentKey = "mediaflow.spotlight.localGrants"
    private static let disabledKey = "mediaflow.spotlight.disabledProfiles"
    private static let publishedKey = "mediaflow.spotlight.published"
    private let defaults: UserDefaults
    private let index: any SpotlightIndexing
    private let snapshots: SpotlightSnapshots?
    private(set) var grants: [String: Grant]
    private var disabled: Set<String>
    private(set) var status = Status.off
    @ObservationIgnored var isBusy: () -> Bool = { false }
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var activeSources: [Source] = []
    @ObservationIgnored private var accessChecks: [UUID: (id: UUID, source: Source, task: Task<JellyfinUser, Error>)] = [:]
    @ObservationIgnored private var verifyBeforeArtwork = false
    @ObservationIgnored private var lastRefresh: Date?
    private(set) var statistics: Statistics?
    private(set) var loadingArtwork = false
    private(set) var progress = 0
    private(set) var progressLimit = 0
    private(set) var refreshID = UUID()
    private(set) var indexSources: [IndexSource] = []
    // Keep a copy across factory reset, which can wipe UserDefaults while deletion is queued.
    @ObservationIgnored private var publishedScope: [String]?
    @ObservationIgnored private var target: [UUID] = []

    init(defaults: UserDefaults, index: any SpotlightIndexing = SpotlightIndex(), snapshots: SpotlightSnapshots? = nil) {
        self.defaults = defaults
        self.index = index
        self.snapshots = snapshots
        publishedScope = defaults.stringArray(forKey: Self.publishedKey)
        disabled = Set(defaults.stringArray(forKey: Self.disabledKey) ?? [])
        let data = defaults.data(forKey: Self.consentKey) ?? Data()
        grants = (try? JSONDecoder().decode([String: Grant].self, from: data)) ?? [:]
    }

    func enable(_ profile: ProfileRef, user: JellyfinUser) {
        guard profile.userID == user.id, profile.serverID == user.serverID,
              let folders = user.spotlightFolders, grants[profile.id] == nil else { return }
        disabled.remove(profile.id)
        grants[profile.id] = Grant(id: UUID(), folders: folders)
        save()
    }

    func enableByDefault(_ profile: ProfileRef, user: JellyfinUser) {
        guard !disabled.contains(profile.id), grants[profile.id] == nil else { return }
        // Earlier builds persisted an empty grants dictionary after switching off, but
        // had no per-profile opt-out key. Keep that device's first returning profile off.
        if grants.isEmpty, defaults.data(forKey: Self.consentKey) != nil,
           defaults.object(forKey: Self.disabledKey) == nil {
            disabled.insert(profile.id)
            save()
            return
        }
        enable(profile, user: user)
    }

    /// A manual opt-out or withdrawn permission survives a launch and a session refresh.
    func disable(_ profile: ProfileRef) {
        disabled.insert(profile.id)
        grants.removeValue(forKey: profile.id)
        save()
        synchronize([])
    }

    func forget(serverID: String, userID: String? = nil) {
        let remaining = grants.filter {
            guard let key = ProfileKey(storageScope: $0.key) else { return false }
            return key.serverID != serverID || (userID != nil && key.userID != userID)
        }
        guard remaining != grants else { return }
        grants = remaining
        save()
        synchronize([])
    }

    func forgetAll() {
        if !grants.isEmpty {
            grants = [:]
            save()
        }
        synchronize([])
    }

    private func save() {
        defaults.set(Array(disabled), forKey: Self.disabledKey)
        defaults.set(try? JSONEncoder().encode(grants), forKey: Self.consentKey)
    }

    // Foreground sync and opening a result can both ask /Users/Me at the same time.
    // Share only the in-flight call for the exact live grant, never a cached permission.
    private func currentUser(_ source: Source) async throws -> JellyfinUser {
        let key = source.grant.id
        if let check = accessChecks[key], check.source.profile == source.profile, isCurrent(check.source) {
            return try await check.task.value
        }
        let id = UUID()
        let task = Task { try await source.user() }
        accessChecks[key] = (id, source, task)
        defer { if accessChecks[key]?.id == id { accessChecks[key] = nil } }
        return try await task.value
    }

    func validate(_ source: Source) async throws -> Bool {
        guard isCurrent(source) else { throw CancellationError() }
        do {
            let user = try await currentUser(source)
            try Task.checkCancellation()
            guard isCurrent(source) else { throw CancellationError() }
            if user.id == source.profile.userID, user.serverID == source.profile.serverID,
               user.spotlightFolders == source.grant.folders { return true }
        } catch let error as APIError where error.isUnauthorized || error.isNotFound {
            guard isCurrent(source) else { throw CancellationError() }
        }
        disable(source.profile)
        return false
    }

    func isCurrent(_ source: Source) -> Bool {
        grants[source.profile.id] == source.grant && source.isCurrent()
    }

    /// Removal and access checks never wait behind playback or an idle timer.
    private func waitForIdle() async throws {
        try Task.checkCancellation()
        var delay = 1
        while isBusy() {
            if status == .updating { status = .waiting }
            try await Task.sleep(for: .seconds(delay))
            delay = min(delay * 2, 8)
        }
        if status == .waiting { status = .updating }
    }

    /// The previous write may already be inside Core Spotlight when the profile changes.
    /// Serialize cleanup behind that write, even if cancellation arrives in the meantime.
    @discardableResult
    func synchronize(_ sources: [Source], reason: Refresh = .ifNeeded) -> Task<Void, Never>? {
        let ids = sources.map(\.grant.id)
        let changed = target != ids
        let recent = !changed && (lastRefresh.map { Date().timeIntervalSince($0) < 900 } ?? false)
        if reason != .manual && !changed {
            if let work, !work.isCancelled, activeSources.allSatisfy({ isCurrent($0) }) {
                if status == .updating || status == .waiting { return work }
                // Brief app switches during a long photo pass must not restart paging Jellyfin.
                if recent {
                    if reason == .foreground { verifyBeforeArtwork = true }
                    return work
                }
            }
            if sources.isEmpty, status == .off, publishedScope == nil, snapshots == nil { return nil }
            if reason == .ifNeeded && recent && work == nil { return nil }
        }
        target = ids
        for (key, check) in accessChecks where !ids.contains(key) || !isCurrent(check.source) {
            check.task.cancel()
            accessChecks[key] = nil
        }
        if changed || ids.isEmpty { statistics = nil }
        loadingArtwork = false
        activeSources = sources
        verifyBeforeArtwork = false
        let old = work
        // If a poster pass was interrupted, resume from the versions in Spotlight.
        let permissionsOnly = reason == .foreground && recent && old == nil
        old?.cancel()
        if !permissionsOnly {
            indexSources = sources.map { IndexSource(id: $0.grant.id, serverName: $0.serverName) }
            progress = 0
            progressLimit = sources.isEmpty ? 0 : 3
            refreshID = UUID()
        }
        status = .updating
        let task = Task(priority: .utility) { [weak self] in
            await old?.value
            guard let self, !Task.isCancelled else { return }
            await AsyncSemaphore.Lane.$requestContext.withValue(.background) {
                await self.refresh(sources, force: reason == .manual, permissionsOnly: permissionsOnly)
            }
            if !Task.isCancelled {
                self.activeSources = []
                self.work = nil
            }
        }
        work = task
        return task
    }

    private func clear() async throws {
        lastRefresh = nil
        statistics = nil
        // Clear both stores even if one of them is temporarily unavailable.
        let removed = await removeSnapshots()
        if publishedScope != nil {
            try await index.clear()
            publishedScope = nil
            defaults.removeObject(forKey: Self.publishedKey)
        }
        if !removed { throw SpotlightCatalog.Failure.incomplete }
    }

    private func removeSnapshots() async -> Bool {
        do { try await snapshots?.clear(); return true }
        catch { return false }
    }

    private func refresh(_ sources: [Source], force: Bool, permissionsOnly: Bool) async {
        let scope = sources.map { $0.grant.id.uuidString }
        do {
            if scope.isEmpty || scope != publishedScope {
                try await clear()
            }
            try Task.checkCancellation()
            guard let owner = sources.first else { status = .off; return }
            if permissionsOnly {
                for source in sources {
                    guard try await validate(source) else { return }
                }
                try Task.checkCancellation()
                progress = 100
                status = .ready(statistics?.count ?? 0)
                return
            }
            var catalog = SpotlightCatalog()
            var deliveries: [UUID: Delivery] = [:]
            for (position, source) in sources.enumerated() {
                guard try await validate(source) else { return }
                try await waitForIdle()
                func percent(_ fraction: Double) -> Int {
                    3 + Int(67 * (Double(position) + min(1, fraction)) / Double(sources.count))
                }
                func advance(_ fraction: Double) {
                    guard !Task.isCancelled else { return }
                    progress = max(progress, percent(fraction))
                }
                advance(0)
                // The first request builds the server's view before any count
                // is available. Bound the estimate to this source's share.
                let preparation = 0.38
                progressLimit = percent(preparation)
                let snapshot = try await pluginCatalog(source, usingPlugin: { page in
                    self.setProvider(.plugin(version: page?.displayVersion), for: source)
                    // Capabilities can change without a new library revision.
                    if let page { deliveries[source.grant.id] = Delivery(page) }
                }) { fraction in
                    if fraction > 0 { advance(preparation + (0.7 - preparation) * fraction) }
                }
                try Task.checkCancellation()
                guard isCurrent(source) else { throw CancellationError() }
                if snapshot == nil {
                    deliveries[source.grant.id] = nil
                    setProvider(.jellyfin, for: source)
                }
                let directory = await source.directory?()
                try await catalog.collect(owner: owner.grant.id, source: source.grant.id, directory: directory,
                                          groupedCast: snapshot?.groupedCast == true) { query in
                    try await self.waitForIdle()
                    guard self.isCurrent(source) else { throw CancellationError() }
                    let offset = query.startIndex ?? 0
                    if let snapshot {
                        let rows = snapshot.items.dropFirst(offset).prefix(query.limit ?? 120)
                        advance(0.7 + 0.3 * Double(offset + rows.count) / Double(max(1, snapshot.items.count)))
                        return .init(items: Array(rows), total: snapshot.items.count)
                    }
                    do {
                        let page = try await source.page(query)
                        try await self.waitForIdle()
                        guard self.isCurrent(source) else { throw CancellationError() }
                        let fraction = Double(offset + page.items.count) / Double(max(1, page.total))
                        advance(preparation + (1 - preparation) * fraction)
                        return page
                    } catch let error as APIError where error.isUnauthorized {
                        if self.isCurrent(source) {
                            self.disable(source.profile)
                        }
                        throw error
                    }
                }
                advance(1)
            }
            // Permissions can change while a large server is being paged.
            try await waitForIdle()
            for source in sources {
                guard try await validate(source) else { return }
            }
            try Task.checkCancellation()
            guard sources.allSatisfy({ isCurrent($0) }) else { throw CancellationError() }
            progress = 73
            let missing = try await publish(catalog.entries, sources: sources, scope: scope,
                                            force: force, incremental: Set(deliveries.keys))
            try Task.checkCancellation()
            guard sources.allSatisfy({ isCurrent($0) }) else { throw CancellationError() }
            lastRefresh = Date()
            progress = 100
            status = .ready(catalog.entries.count)
            loadingArtwork = !missing.isEmpty
            defer { loadingArtwork = false }
            try await addPosters(missing, sources: sources, deliveries: deliveries)
        } catch {
            guard !Task.isCancelled else { return }
            indexSources = []
            // A partial response, a lost session or an unverifiable policy must never leave
            // a possibly unauthorized catalog visible on a shared device.
            do {
                try await clear()
                if !Task.isCancelled { status = sources.isEmpty ? .off : .failed }
            } catch {
                if !Task.isCancelled { status = .cleanupFailed }
            }
        }
    }

    private func setProvider(_ provider: IndexSource.Provider, for source: Source) {
        guard !Task.isCancelled, isCurrent(source),
              let i = indexSources.firstIndex(where: { $0.id == source.grant.id }) else { return }
        indexSources[i].provider = provider
    }

    private func pluginCatalog(_ source: Source, usingPlugin: (SpotlightServer.Page?) -> Void,
                               advance: (Double) -> Void) async throws -> SpotlightSnapshots.Snapshot? {
        guard let plugin = source.plugin else { return nil }
        do {
            let result = try await plugin.sync(profile: source.profile, grant: source.grant.id, cache: snapshots,
                                               usingPlugin: usingPlugin) { fraction in
                try await self.waitForIdle()
                guard self.isCurrent(source) else { throw CancellationError() }
                advance(fraction)
            }
            if let result { return result }
        } catch is CancellationError {
            throw CancellationError()
        } catch SpotlightServer.Failure.wrongViewer {
            throw SpotlightServer.Failure.wrongViewer
        } catch let error as APIError where error.isUnauthorized {
            if isCurrent(source) { disable(source.profile) }
            throw error
        } catch {
            // A stale revision, an incomplete reply or the plugin disappearing
            // mid-sync must restart via Jellyfin, never publish a partial catalog.
            LogTap.shared.note("[Spotlight] catalogFallback=Jellyfin")
        }
        try Task.checkCancellation()
        guard isCurrent(source) else { throw CancellationError() }
        await snapshots?.remove(source.grant.id)
        return nil
    }

    private func publish(_ entries: [String: SpotlightCatalog.Entry], sources: [Source], scope: [String],
                         force: Bool, incremental: Set<UUID>) async throws -> [SpotlightCatalog.Entry] {
        // Reconcile against what Spotlight actually retained, even after a cold launch.
        // Never tear down a valid domain just because the process restarted.
        try await waitForIdle()
        let old = publishedScope == nil ? [:] : try await index.records()
        try await waitForIdle()
        progress = 78
        publishedScope = scope
        defaults.set(scope, forKey: Self.publishedKey)
        let plan = try await Self.changes(entries, old: old, force: force, incremental: incremental)
        try Task.checkCancellation()
        progress = 83
        try await snapshots?.pruneArtwork(keeping: plan.artworkKeys)
        try Task.checkCancellation()
        if !plan.removed.isEmpty { try await index.remove(plan.removed) }
        for start in stride(from: 0, to: plan.text.count, by: 150) {
            try await waitForIdle()
            guard sources.allSatisfy({ isCurrent($0) }) else { throw CancellationError() }
            try await index.write(Array(plan.text.dropFirst(start).prefix(150)))
            try Task.checkCancellation()
            progress = 83 + 16 * min(start + 150, plan.text.count) / plan.text.count
        }
        try Task.checkCancellation()
        guard sources.allSatisfy({ isCurrent($0) }) else { throw CancellationError() }
        statistics = plan.statistics
        let counts = plan.statistics
        LogTap.shared.note("[Spotlight] movies=\(counts.movies) series=\(counts.series) actors=\(counts.actors) indexedBeforeSync=\(old.count) added=\(plan.added) removed=\(plan.removed.count) postersPending=\(plan.images.count)")
        return plan.images
    }

    nonisolated private struct Changes: Sendable {
        var removed: [String] = []
        var text: [SpotlightCatalog.Entry] = []
        var images: [SpotlightCatalog.Entry] = []
        var statistics = Statistics()
        var artworkKeys = Set<String>()
        var added = 0
    }

    @concurrent private static func changes(_ entries: [String: SpotlightCatalog.Entry],
                                            old: [String: SpotlightCatalog.Record], force: Bool,
                                            incremental: Set<UUID>) async throws -> Changes {
        var plan = Changes()
        plan.removed = old.keys.filter { entries[$0] == nil }
        var photos: [SpotlightCatalog.Entry] = []
        let cutoff = Date().addingTimeInterval(86400)
        for (id, var entry) in entries {
            try Task.checkCancellation()
            var record = old[id]
            if let previous = record, previous.hasOriginal != entry.hasOriginal || previous.version == nil || previous.expiration <= .now {
                if previous.hasOriginal && !entry.hasOriginal { plan.removed.append(id) }
                record = nil
            }
            if record == nil { plan.added += 1 }
            // A partial update preserves the original expiration on macOS. Replace a
            // near-expiry item in place, keeping its current poster until the new one arrives.
            let renew = record.map { $0.expiration < cutoff } ?? false
            entry.isUpdate = record != nil && !renew
            if let poster = entry.posterVersion {
                if let key = entry.artworkKey { plan.artworkKeys.insert(key) }
                entry.keepPoster = record?.containsPoster(poster) == true
                if entry.keepPoster && !renew { plan.statistics.avoidedDownloads += 1 }
                if entry.keepPoster { entry.retainedBytes = record?.imageBytes }
                if !entry.keepPoster || renew {
                    var artwork = entry
                    artwork.isUpdate = !renew
                    if entry.route.kind == .person { photos.append(artwork) }
                    else { plan.images.append(artwork) }
                }
            }
            plan.statistics.record(entry)
            if entry.keepPoster { entry.isUpdate = true }
            if !force || incremental.contains(entry.route.source),
               record?.version == entry.version, !renew || entry.keepPoster { continue }
            plan.text.append(entry)
        }
        plan.images += photos
        return plan
    }

    private struct Delivery {
        let revision: String
        var limit: Int

        init(_ page: SpotlightServer.Page) {
            revision = page.revision
            let advertised = page.imageBatchLimit ?? 0
            limit = advertised > 0 ? min(advertised, SpotlightServer.Batch.maximum) : SpotlightServer.Batch.legacyLimit
        }
    }

    /// Two requests at a time on the background lane. Keep at most one small batch
    /// of JPEGs in memory, and never let failed artwork hide an indexed title.
    private func addPosters(_ entries: [SpotlightCatalog.Entry], sources: [Source],
                            deliveries: [UUID: Delivery]) async throws {
        var plugins = deliveries
        var batch: [SpotlightCatalog.Entry] = []
        // Keep posters ahead of portraits without mixing grants in a request.
        let grouped = deliveries.isEmpty ? entries : [false, true].flatMap { portrait in
            sources.flatMap { source in
                entries.filter { $0.route.source == source.grant.id && ($0.route.kind == .person) == portrait }
            }
        }
        var remaining = grouped[...]
        var written = 0
        var failures: [UUID: Int] = [:]
        var deferred = 0
        while let first = remaining.first {
            try await waitForIdle()
            if verifyBeforeArtwork {
                verifyBeforeArtwork = false
                for source in sources {
                    guard try await validate(source) else { return }
                }
                try await waitForIdle()
            }
            guard !Task.isCancelled, sources.allSatisfy({ isCurrent($0) }) else { return }
            let key = first.route.source
            let results: [ArtworkResult]
            if failures[key, default: 0] >= 3 {
                let count = remaining.prefix { $0.route.source == key }.count
                deferred += count
                remaining = remaining.dropFirst(count)
                results = []
            } else if let delivery = plugins[key], let source = sources.first(where: { $0.grant.id == key }),
                      let plugin = source.plugin {
                let chunk = Array(remaining.prefix(delivery.limit).prefix { $0.route.source == key })
                do {
                    results = try await loadBatch(chunk, plugin: plugin, revision: delivery.revision, source: source)
                } catch let error as APIError where error.isUnauthorized {
                    if !Task.isCancelled, isCurrent(source) { disable(source.profile) }
                    return
                } catch APIError.httpError(409, _) {
                    // This snapshot no longer proves access to its cast. Check policy
                    // again, and let the next catalog pass pick up the new revision.
                    guard try await validate(source) else { return }
                    lastRefresh = nil
                    results = [.throttled(key)]
                } catch APIError.httpError(429, _) {
                    results = [.throttled(key)]
                } catch is CancellationError {
                    throw CancellationError()
                } catch where chunk.count > SpotlightServer.Batch.legacyLimit && Self.retrySmaller(error) {
                    // A proxy may have a lower body size or timeout than Jellyfin.
                    // Retry the same IDs and keep this grant on smaller batches.
                    plugins[key]?.limit = SpotlightServer.Batch.legacyLimit
                    continue
                } catch let error as APIError where Self.isTemporary(error) {
                    results = [.unavailable(key)]
                } catch {
                    // Unsupported or malformed binary response. Retry the same IDs
                    // through normal Jellyfin for this grant only.
                    plugins[key] = nil
                    continue
                }
                remaining = remaining.dropFirst(chunk.count)
            } else {
                remaining = remaining.dropFirst()
                let second = remaining.first?.route.source == key ? remaining.popFirst() : nil
                async let a = loadPoster(first, sources: sources)
                async let b = loadPoster(second, sources: sources)
                results = await [a, b]
            }
            guard !Task.isCancelled, sources.allSatisfy({ isCurrent($0) }) else { return }
            for result in results {
                switch result {
                case .loaded(let image):
                    if failures[image.route.source] != 3 { failures[image.route.source] = nil }
                    batch.append(image)
                case .unavailable(let server):
                    failures[server] = min(3, failures[server, default: 0] + 1)
                case .throttled(let server):
                    failures[server] = 3
                case .missing: break
                }
            }
            if failures.values.filter({ $0 >= 3 }).count == sources.count {
                deferred += remaining.count
                remaining = []
            }
            if !batch.isEmpty && (batch.count >= 24 || remaining.isEmpty) {
                do {
                    try await waitForIdle()
                    guard sources.allSatisfy({ isCurrent($0) }) else { return }
                    try await index.write(batch)
                    await snapshots?.store(batch)
                    guard !Task.isCancelled, sources.allSatisfy({ isCurrent($0) }) else { return }
                } catch { return }
                if var counts = statistics {
                    for entry in batch { counts.wroteImage(entry) }
                    statistics = counts
                }
                written += batch.count
                batch.removeAll(keepingCapacity: true)
            }
        }
        if !entries.isEmpty { LogTap.shared.note("[Spotlight] postersSent=\(written) pendingAtStart=\(entries.count) deferred=\(deferred)") }
    }

    private enum ArtworkResult: Sendable {
        case loaded(SpotlightCatalog.Entry), missing, unavailable(UUID), throttled(UUID)
    }

    private static func isTemporary(_ error: APIError) -> Bool {
        switch error {
        case .httpError(500...599, _), .networkError, .timeout, .serverUnreachable,
             .certificateUntrusted, .localNetworkDenied: true
        default: false
        }
    }

    private static func retrySmaller(_ error: Error) -> Bool {
        switch error {
        case APIError.httpError(400, _), APIError.httpError(413, _), APIError.timeout, SpotlightServer.Failure.invalid:
            return true
        default: return false
        }
    }

    private func loadBatch(_ entries: [SpotlightCatalog.Entry], plugin: SpotlightServer,
                           revision: String, source: Source) async throws -> [ArtworkResult] {
        var results: [ArtworkResult] = []
        var missing: [SpotlightCatalog.Entry] = []
        for entry in entries {
            try await waitForIdle()
            guard isCurrent(source) else { throw CancellationError() }
            if let local = await localArtwork(entry, source: source) {
                results.append(.loaded(local))
            } else { missing.append(entry) }
        }
        if missing.isEmpty { return results }
        try await waitForIdle()
        guard isCurrent(source) else { throw CancellationError() }
        let request = SpotlightServer.Batch(revision: revision, ids: missing.map(\.route.itemID))
        let frames = try request.frames(try await plugin.pictures(request))
        for var entry in missing {
            try await waitForIdle()
            guard isCurrent(source) else { throw CancellationError() }
            if let frame = frames[entry.route.itemID],
               let bytes = await SpotlightPoster.thumbnail(frame, portrait: entry.route.kind == .person) {
                entry.thumbnail = bytes
                results.append(.loaded(entry))
            } else {
                // A missing derivative (e.g. GIF) can still work via Jellyfin's
                // single-image route. Preserve the same local size/format checks.
                let fallback = await loadPoster(entry, sources: [source], checkedCache: true)
                results.append(fallback)
                if case .throttled = fallback { break }
                if case .unavailable = fallback { break }
            }
        }
        return results
    }

    private func localArtwork(_ entry: SpotlightCatalog.Entry, source: Source) async -> SpotlightCatalog.Entry? {
        guard let tag = entry.posterTag else { return nil }
        var local = entry
        if let bytes = await snapshots?.thumbnail(entry) {
            local.thumbnail = bytes
            local.localThumbnail = true
        } else if let bytes = await source.plugin?.cached?(.init(
            itemID: entry.route.itemID, tag: tag, portrait: entry.route.kind == .person
        )) {
            local.thumbnail = bytes
        } else { return nil }
        local.reusedThumbnail = true
        return local
    }

    private func loadPoster(_ entry: SpotlightCatalog.Entry?, sources: [Source], checkedCache: Bool = false) async -> ArtworkResult {
        guard !Task.isCancelled, var entry, let tag = entry.posterTag,
              let source = sources.first(where: { $0.grant.id == entry.route.source }),
              isCurrent(source) else { return .missing }
        if !checkedCache, let local = await localArtwork(entry, source: source) { return .loaded(local) }
        guard !Task.isCancelled, isCurrent(source), let fetch = source.poster else { return .missing }
        do {
            guard let bytes = try await fetch(.init(itemID: entry.route.itemID, tag: tag,
                                                     portrait: entry.route.kind == .person)) else { return .missing }
            entry.thumbnail = bytes
            return .loaded(entry)
        } catch let error as APIError where error.isUnauthorized {
            if !Task.isCancelled, isCurrent(source) {
                disable(source.profile)
            }
        } catch let error as APIError {
            // Defer this server until the next refresh after throttling or a run of
            // transient failures. An individual missing portrait is not an outage.
            switch error {
            case .httpError(429, _): return .throttled(source.grant.id)
            default:
                if Self.isTemporary(error) { return .unavailable(source.grant.id) }
            }
        } catch {
            return .missing
        }
        return .missing
    }
}
#endif
