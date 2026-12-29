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
        var directory: ((_ refresh: Bool) async -> PersonDirectory?)?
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
        case ifNeeded, foreground, scheduled, manual, retry
    }

    nonisolated struct Statistics: Codable, Equatable, Sendable {
        var movies = 0, series = 0, actors = 0
        var collections: Int?, directors: Int?, dualRoles: Int?
        var posters = 0, photos = 0
        var availablePosters = 0, availablePhotos = 0
        var posterBytes = 0, photoBytes = 0, textBytes = 0
        var unmeasuredPosters = 0, unmeasuredPhotos = 0
        var mergedActors = 0, avoidedDownloads = 0

        var count: Int { movies + series + actors + (collections ?? 0) + (directors ?? 0) - (dualRoles ?? 0) }
        var totalBytes: Int { textBytes + posterBytes + photoBytes }

        mutating func record(_ entry: SpotlightCatalog.Entry) {
            switch entry.route.kind {
            case .movie: movies += 1
            case .series: series += 1
            case .collection: collections = (collections ?? 0) + 1
            case .person:
                if entry.credits != .directing { actors += 1 }
                if entry.credits != nil { directors = (directors ?? 0) + 1 }
                if entry.credits == .actingAndDirecting { dualRoles = (dualRoles ?? 0) + 1 }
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
    let index: any SpotlightIndexing
    let snapshots: SpotlightSnapshots?
    private(set) var grants: [String: Grant]
    private var disabled: Set<String>
    private(set) var status = Status.off
    @ObservationIgnored var isBusy: () -> Bool = { false }
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var activeSources: [Source] = []
    @ObservationIgnored private var accessChecks: [UUID: (id: UUID, source: Source, task: Task<JellyfinUser, Error>)] = [:]
    @ObservationIgnored var verifyBeforeArtwork = false
    @ObservationIgnored var lastRefresh: Date?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var publicationCheck: Task<Void, Never>?
    @ObservationIgnored private var retryCount = 0
    @ObservationIgnored var checkpoint: SpotlightCheckpoint?
    @ObservationIgnored private var needsReplacement: Bool
    @ObservationIgnored var allowsParallelImages: () -> Bool = { true }
    @ObservationIgnored var cancelTransfers: () -> Void = {}
    private static let stagingKey = "mediaflow.spotlight.staging"
    private static let replacementKey = "mediaflow.spotlight.needsReplacement"
    private static let textProgressKey = "mediaflow.spotlight.textProgress"
    nonisolated static let checkInterval: TimeInterval = 15 * 60
    // Spread periodic requests from devices that opened the same library together.
    nonisolated static var scheduledInterval: TimeInterval { checkInterval + .random(in: 0...30) }
    static let reconciliationInterval: TimeInterval = 60 * 60

    enum Pause: Equatable { case busy, server, retry, unavailable, index, stopped }
    var pause: Pause?
    var nextRetry: Date?
    var lastChecked: Date?
    var remainingImages: Int {
        guard let statistics else { return 0 }
        return max(0, statistics.availablePhotos + statistics.availablePosters - statistics.posters - statistics.photos)
    }
    var statistics: Statistics?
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
        needsReplacement = defaults.bool(forKey: Self.replacementKey)
        publishedScope = defaults.stringArray(forKey: Self.publishedKey)
        disabled = Set(defaults.stringArray(forKey: Self.disabledKey) ?? [])
        let data = defaults.data(forKey: Self.consentKey) ?? Data()
        grants = (try? JSONDecoder().decode([String: Grant].self, from: data)) ?? [:]
    }

    func russianName(for person: LibraryPerson, profile: ProfileRef) async -> String? {
        guard let grant = grants[profile.id], let snapshots else { return nil }
        let name = await snapshots.russianName(for: person, grant: grant.id)
        return grants[profile.id] == grant ? name : nil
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
    func waitForIdle() async throws {
        try Task.checkCancellation()
        var delay = 1
        defer { if pause == .busy { pause = nil } }
        while isBusy() {
            if loadingArtwork { pause = .busy }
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
        let recent = !changed && (lastRefresh.map { (0..<Self.checkInterval).contains(Date().timeIntervalSince($0)) } ?? false)
        if !changed {
            if let work, !work.isCancelled, activeSources.allSatisfy({ isCurrent($0) }) {
                if reason == .foreground || reason == .scheduled { verifyBeforeArtwork = true }
                return work
            }
            if sources.isEmpty, status == .off, publishedScope == nil, snapshots == nil { return nil }
            if reason == .ifNeeded && recent && work == nil { return nil }
        }
        publicationCheck?.cancel()
        publicationCheck = nil
        let permissionsOnly = reason == .foreground && recent && work == nil && (nextRetry.map { $0 > .now } ?? true)
        if !permissionsOnly {
            retryTask?.cancel()
            nextRetry = nil
            pause = nil
        }
        target = ids
        for (key, check) in accessChecks where !ids.contains(key) || !isCurrent(check.source) {
            check.task.cancel()
            accessChecks[key] = nil
        }
        if changed || ids.isEmpty {
            statistics = nil
            checkpoint = nil
            lastChecked = nil
            retryCount = 0
            if !activeSources.isEmpty || ids.isEmpty { cancelTransfers() }
        }
        loadingArtwork = false
        activeSources = sources
        verifyBeforeArtwork = false
        let old = work
        old?.cancel()
        if !permissionsOnly && (changed || reason == .manual || statistics == nil) {
            indexSources = sources.map { IndexSource(id: $0.grant.id, serverName: $0.serverName) }
            let staging = defaults.stringArray(forKey: Self.stagingKey)
            progress = (staging ?? publishedScope) == ids.map(\.uuidString) ? defaults.integer(forKey: Self.textProgressKey) : 0
            progressLimit = sources.isEmpty ? 0 : 3
            refreshID = UUID()
            status = .updating
        }
        let task = Task(priority: .utility) { [weak self] in
            await old?.value
            guard let self, !Task.isCancelled else { return }
            await AsyncSemaphore.Lane.$requestContext.withValue(.background) {
                await self.refresh(sources, force: reason == .manual, permissionsOnly: permissionsOnly)
                if !permissionsOnly, await self.completeDirectories(sources) {
                    // Revalidate access and the catalog. A directory can never
                    // authorize a new person or replay a previous profile's data.
                    await self.refresh(sources, force: false, permissionsOnly: false)
                }
            }
            if !Task.isCancelled {
                self.activeSources = []
                self.work = nil
            }
        }
        work = task
        return task
    }

    // The full directory can be large. Publish the cast and deliver images first.
    // Share search's existing per-viewer cache, in-flight request and retry policy.
    private func completeDirectories(_ sources: [Source]) async -> Bool {
        // A missing image may be deferred for hours. Don't defer its name with it.
        guard case .ready = status, nextRetry == nil || pause == .unavailable, !Task.isCancelled,
              let missing = checkpoint?.missingDirectories, !missing.isEmpty else { return false }
        var updated = false
        for source in sources where missing.contains(source.grant.id) {
            do { try await waitForIdle() } catch { return false }
            guard isCurrent(source) else { return false }
            if await source.directory?(true)?.isFresh == true { updated = true }
            guard !Task.isCancelled, isCurrent(source) else { return false }
        }
        return updated && sources.allSatisfy { isCurrent($0) }
    }

    private func clear() async throws {
        cancelTransfers()
        checkpoint = nil
        lastChecked = nil
        needsReplacement = false
        defaults.removeObject(forKey: Self.replacementKey)
        defaults.removeObject(forKey: Self.stagingKey)
        defaults.removeObject(forKey: Self.textProgressKey)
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

    // The OS may keep the client state after the searchable rows have gone
    // missing. Read one known version before reusing a nonempty local snapshot.
    private func canReuse(_ saved: SpotlightCheckpoint, token: Data) async -> Bool {
        guard await index.currentCommit() == token else { return false }
        return (try? await hasVisibleSample(saved)) == true
    }

    private func hasVisibleSample(_ saved: SpotlightCheckpoint) async throws -> Bool {
        if saved.stats.count == 0 { return true }
        guard let (id, row) = await snapshots?.confirmed(firstOnly: true)?.first,
              let version = row.version else { return false }
        return try await index.visible(id, version: version, original: row.hasOriginal, within: .seconds(12))
    }

    /// A fast response is never permission to publish a saved catalog. Check the user
    /// and verify the revision of each server before consuming the saved queue.
    private func resume(_ sources: [Source], from saved: SpotlightCheckpoint,
                        prefetched: inout [UUID: SpotlightServer.Page]) async throws -> Bool {
        guard let snapshots, let token = saved.token, !needsReplacement,
              saved.format == SpotlightCheckpoint.currentFormat,
              saved.scope == sources.map(\.grant.id),
              (0..<Self.reconciliationInterval).contains(Date().timeIntervalSince(saved.reconciled)) else { return false }
        var deliveries = [UUID: Delivery]()
        for source in sources {
            try await waitForIdle()
            guard isCurrent(source) else { throw CancellationError() }
            let key = source.grant.id
            // A directory can finish between launches even with the same plugin revision.
            if saved.missingDirectories?.contains(key) == true,
               await source.directory?(false)?.isFresh == true { return false }
            guard let revision = saved.revisions[key] else {
                // Jellyfin has no cheap version check. Always re-list before resuming images.
                guard saved.pending == 0, lastRefresh != nil else { return false }
                setProvider(.jellyfin, for: source)
                continue
            }
            guard let plugin = source.plugin else { return false }
            let page: SpotlightServer.Page
            do {
                guard try await plugin.supported() else { return false }
                page = try await plugin.page(.init(since: revision, revision: nil, offset: 0))
            } catch is CancellationError { throw CancellationError() }
            catch let error as APIError where error.isUnauthorized {
                if isCurrent(source) { disable(source.profile) }
                throw error
            } catch { return false }
            guard page.serverId == source.profile.serverID, page.userId == source.profile.userID else {
                throw SpotlightServer.Failure.wrongViewer
            }
            prefetched[key] = page
            guard page.validSchema, page.people?.isEmpty != false, page.revision == revision, page.baseline == revision,
                  page.changeCount == 0, page.offset == 0, page.items.isEmpty, page.removed.isEmpty,
                  page.total == saved.totals?[key], (page.groupedCast == true) == saved.grouped?[key] else { return false }
            setProvider(.plugin(version: page.displayVersion), for: source)
            deliveries[key] = Delivery(page)
        }
        try Task.checkCancellation()
        guard await canReuse(saved, token: token) else { return false }
        let pending = saved.pending == 0 ? [] : await snapshots.pending()
        guard let pending, pending.count == saved.pending,
              pending.allSatisfy({ $0.route.owner == saved.scope.first && saved.scope.contains($0.route.source) }) else { return false }
        try Task.checkCancellation()
        guard sources.allSatisfy({ isCurrent($0) }) else { throw CancellationError() }
        var current = saved
        current.checked = .now
        checkpoint = current
        await snapshots.commit(current)
        try Task.checkCancellation()
        statistics = current.stats
        retryCount = current.failures
        if let until = current.retryAfter, until > Date(), !pending.isEmpty {
            ready()
            scheduleRetry(sources, reason: .retry, after: until.timeIntervalSinceNow,
                          pause: (current.unavailable?.count == pending.count) ? .unavailable : .retry)
            retryCount = current.failures
        } else {
            try await deliver(pending, sources: sources, deliveries: deliveries)
        }
        return true
    }

    // A delayed system purge after reinstall can land just after a successful
    // search. Check once after the first pass, without holding up foreground work.
    private func verifyFirstPublication(_ sources: [Source]) {
        guard let snapshots, let state = checkpoint, let token = state.token, state.stats.count > 0 else { return }
        publicationCheck = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            // An earlier instance must not restart work after its persistent
            // checkpoint has been replaced, invalidated or removed on sign-out.
            guard let self, self.work == nil, !self.isBusy(), !Task.isCancelled,
                  sources.allSatisfy({ self.isCurrent($0) }),
                  let current = await snapshots.checkpoint(), current.token == token,
                  current.scope == state.scope, current.checked == state.checked else { return }
            let visible = try? await self.hasVisibleSample(current)
            guard !Task.isCancelled, self.work == nil, !self.isBusy(),
                  sources.allSatisfy({ self.isCurrent($0) }) else { return }
            self.publicationCheck = nil
            if visible == false {
                // Re-check the live account and catalog. Never republish a saved
                // row directly, even if the user was authorized five seconds ago.
                self.synchronize(sources, reason: .retry)
            } else if visible == nil {
                self.lastRefresh = nil
                self.scheduleRetry(sources, pause: .index)
            }
        }
    }

    private func ready() {
        lastRefresh = Date()
        lastChecked = lastRefresh
        progress = 100
        defaults.removeObject(forKey: Self.textProgressKey)
        defaults.removeObject(forKey: Self.stagingKey)
        status = .ready(statistics?.count ?? 0)
    }

    func scheduleRetry(_ sources: [Source], reason: Refresh = .retry, after: TimeInterval? = nil, pause: Pause) {
        let delay = max(1, after ?? min(900, 5 * pow(2, Double(min(8, retryCount)))))
        retryCount = min(9, retryCount + 1)
        self.pause = pause
        nextRetry = Date(timeIntervalSinceNow: delay)
        retryTask?.cancel()
        retryTask = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !Task.isCancelled, sources.allSatisfy({ self.isCurrent($0) }) else { return }
            self.synchronize(sources, reason: reason)
        }
    }

    private func deliver(_ pending: [SpotlightCatalog.Entry], sources: [Source],
                         deliveries: [UUID: Delivery]) async throws {
        ready()
        loadingArtwork = !pending.isEmpty
        defer { loadingArtwork = false }
        if !pending.isEmpty { try await addPosters(pending, sources: sources, deliveries: deliveries) }
        try Task.checkCancellation()
        if nextRetry == nil { retryCount = 0; pause = nil }
        if var state = checkpoint {
            state.failures = retryCount
            state.retryAfter = nextRetry
            checkpoint = state
            await snapshots?.commit(state)
        }
    }

    var hasActivePass: Bool { work?.isCancelled == false }

    func stopFromActivity() {
        work?.cancel()
        publicationCheck?.cancel()
        cancelTransfers()
        retryTask?.cancel()
        nextRetry = nil
        pause = .stopped
        loadingArtwork = false
        status = .ready(statistics?.count ?? 0)
        lastRefresh = nil
    }

    private func refresh(_ sources: [Source], force: Bool, permissionsOnly: Bool) async {
        let scope = sources.map { $0.grant.id.uuidString }
        var verifiedUnchanged = false
        do {
            let currentScope = publishedScope ?? defaults.stringArray(forKey: Self.stagingKey)
            if scope.isEmpty || scope != currentScope {
                try await clear()
            }
            try Task.checkCancellation()
            guard let owner = sources.first else { status = .off; return }
            for source in sources {
                guard try await validate(source) else { return }
            }
            try Task.checkCancellation()
            if permissionsOnly {
                // Spotlight can purge the domain while the app is in the background.
                // Keep the normal server interval if one local row is still visible.
                var visible = true
                if let checkpoint, snapshots != nil, !isBusy() {
                    do { visible = try await hasVisibleSample(checkpoint) }
                    catch is CancellationError { throw CancellationError() }
                    catch { throw PublicationPending() }
                }
                try Task.checkCancellation()
                if visible {
                    progress = 100
                    status = .ready(statistics?.count ?? 0)
                    return
                }
                lastRefresh = nil
            }
            let saved = await snapshots?.checkpoint()
            var prefetched = [UUID: SpotlightServer.Page]()
            if let saved, saved.scope == sources.map(\.grant.id), !needsReplacement {
                lastChecked = saved.checked
                if !force, try await resume(sources, from: saved, prefetched: &prefetched) { return }
            }
            try Task.checkCancellation()
            if status != .updating {
                status = .updating
                progress = defaults.integer(forKey: Self.textProgressKey)
                refreshID = UUID()
            }
            defaults.set(scope, forKey: Self.stagingKey)
            var catalog = SpotlightCatalog()
            var deliveries: [UUID: Delivery] = [:]
            for (position, source) in sources.enumerated() {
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
                let snapshot = try await pluginCatalog(source, first: prefetched[source.grant.id], usingPlugin: { page in
                    self.setProvider(.plugin(version: page?.displayVersion), for: source)
                    // Capabilities can change without a new library revision.
                    if let page { deliveries[source.grant.id] = Delivery(page) }
                }) { fraction in
                    if fraction > 0 {
                        advance(preparation + (0.7 - preparation) * fraction)
                        defaults.set(progress, forKey: Self.textProgressKey)
                    }
                }
                try Task.checkCancellation()
                guard isCurrent(source) else { throw CancellationError() }
                if snapshot == nil {
                    deliveries[source.grant.id] = nil
                    setProvider(.jellyfin, for: source)
                }
                let directory = await source.directory?(false)
                try await catalog.collect(owner: owner.grant.id, source: source.grant.id, directory: directory,
                                          groupedCast: snapshot?.groupedCast == true, separatePeople: snapshot?.people) { query in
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
            verifiedUnchanged = deliveries.count == sources.count && saved?.revisions == deliveries.mapValues(\.revision)
            progress = max(progress, 73)
            defaults.set(progress, forKey: Self.textProgressKey)
            let firstPublication = publishedScope == nil
            let plan = try await publish(catalog.entries, sources: sources, scope: scope,
                                         force: force, incremental: Set(deliveries.keys), saved: saved)
            let missing = plan.images
            try Task.checkCancellation()
            guard sources.allSatisfy({ isCurrent($0) }) else { throw CancellationError() }
            let now = Date()
            var state = SpotlightCheckpoint(scope: sources.map(\.grant.id),
                                            revisions: deliveries.mapValues(\.revision),
                                            reconciled: plan.reconciled, checked: now,
                                            stats: statistics ?? .init(), token: await index.lastCommit(),
                                            pending: missing.count)
            state.totals = deliveries.mapValues(\.total)
            state.grouped = deliveries.mapValues(\.grouped)
            state.missingDirectories = sources.compactMap {
                $0.directory != nil && catalog.missingDirectories.contains($0.grant.id) ? $0.grant.id : nil
            }
            if !force, let previous = saved?.unavailable, !previous.isEmpty {
                // A different image tag creates a different key and bypasses the cooldown.
                state.unavailable = previous.filter { plan.artworkKeys.contains($0.key) && $0.value > now }
            }
            if state.token == nil { state.token = await index.currentCommit() }
            checkpoint = state
            await snapshots?.begin(state, queue: missing, records: plan.confirmed)
            try Task.checkCancellation()
            try await deliver(missing, sources: sources, deliveries: deliveries)
            try Task.checkCancellation()
            if firstPublication { verifyFirstPublication(sources) }
        } catch {
            guard !Task.isCancelled else { return }
            lastRefresh = nil
            // Access has been revalidated and required deletions have succeeded.
            // Keep searchable items, but never checkpoint an unconfirmed text pass.
            if error is PublicationPending, sources.allSatisfy({ isCurrent($0) }) {
                status = .failed
                scheduleRetry(sources, pause: .index)
                LogTap.shared.note("[Spotlight] publicationPending retry=scheduled")
                return
            }
            let transient = (error as? APIError).map(Self.isTemporary) == true
            let readFailure = error is ReadFailure
            // A missed /Users/Me check must hide public results. Keep only the
            // protected local cache, bound to this exact grant, for a verified replay.
            if (transient || readFailure), !sources.isEmpty, sources.allSatisfy({ isCurrent($0) }) {
                do {
                    if publishedScope != nil, !needsReplacement, !(readFailure && verifiedUnchanged) {
                        try await index.clear()
                        needsReplacement = true
                        defaults.set(true, forKey: Self.replacementKey)
                        await snapshots?.invalidate()
                        checkpoint = nil
                    }
                    guard !Task.isCancelled else { return }
                    status = .failed
                    scheduleRetry(sources, pause: readFailure ? .index : .retry)
                } catch {
                    status = .cleanupFailed
                    scheduleRetry(sources, pause: .index)
                }
                return
            }
            indexSources = []
            do {
                try await clear()
                if !Task.isCancelled { status = sources.isEmpty ? .off : .failed }
            } catch {
                if !Task.isCancelled { status = .cleanupFailed }
            }
        }
    }

    private struct PublicationPending: Error {}

    private struct ReadFailure: LocalizedError {
        nonisolated var errorDescription: String? { String(localized: "error.unexpected") }
    }

    private func setProvider(_ provider: IndexSource.Provider, for source: Source) {
        guard !Task.isCancelled, isCurrent(source),
              let i = indexSources.firstIndex(where: { $0.id == source.grant.id }) else { return }
        indexSources[i].provider = provider
    }

    private func pluginCatalog(_ source: Source, first: SpotlightServer.Page?, usingPlugin: (SpotlightServer.Page?) -> Void,
                               advance: (Double) -> Void) async throws -> SpotlightSnapshots.Snapshot? {
        guard let plugin = source.plugin else { return nil }
        do {
            let result = try await plugin.sync(profile: source.profile, grant: source.grant.id, cache: snapshots, prefetched: first,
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
                         force: Bool, incremental: Set<UUID>, saved: SpotlightCheckpoint?) async throws -> Changes {
        // Use the acknowledged versions for a delta only. Reconcile against the OS
        // every hour even if the server changes on every check, and on any mismatch.
        try await waitForIdle()
        let old: [String: SpotlightCatalog.Record]
        var reconciled = Date()
        if publishedScope == nil || needsReplacement {
            old = [:]
        } else if !force, incremental.count == sources.count, let saved, let token = saved.token,
                  saved.scope == sources.map(\.grant.id), saved.format == SpotlightCheckpoint.currentFormat,
                  (0..<Self.reconciliationInterval).contains(reconciled.timeIntervalSince(saved.reconciled)),
                  await canReuse(saved, token: token), let versions = await snapshots?.confirmed(),
                  versions.count == saved.stats.count {
            old = versions
            reconciled = saved.reconciled
        } else {
            do { old = try await index.records() }
            catch is CancellationError { throw CancellationError() }
            catch { throw ReadFailure() }
        }
        try await waitForIdle()
        progress = max(78, progress)
        await snapshots?.invalidate()
        checkpoint = nil
        needsReplacement = false
        defaults.removeObject(forKey: Self.replacementKey)
        publishedScope = scope
        defaults.set(scope, forKey: Self.publishedKey)
        let plan = try await Self.changes(entries, old: old, force: force, incremental: incremental,
                                          reconciled: reconciled)
        try Task.checkCancellation()
        progress = max(83, progress)
        try await snapshots?.pruneArtwork(keeping: plan.artworkKeys)
        try Task.checkCancellation()
        if !plan.removed.isEmpty { try await index.remove(plan.removed) }
        for start in stride(from: 0, to: plan.text.count, by: 150) {
            try await waitForIdle()
            guard sources.allSatisfy({ isCurrent($0) }) else { throw CancellationError() }
            do { try await index.write(Array(plan.text.dropFirst(start).prefix(150))) }
            catch is CancellationError { throw CancellationError() }
            catch { throw PublicationPending() }
            try Task.checkCancellation()
            progress = max(progress, 83 + 16 * min(start + 150, plan.text.count) / plan.text.count)
            defaults.set(progress, forKey: Self.textProgressKey)
        }
        if let last = plan.text.last {
            do { try await index.confirm(last) }
            catch is CancellationError { throw CancellationError() }
            catch { throw PublicationPending() }
        }
        try Task.checkCancellation()
        guard sources.allSatisfy({ isCurrent($0) }) else { throw CancellationError() }
        statistics = plan.statistics
        let counts = plan.statistics
        LogTap.shared.note("[Spotlight] movies=\(counts.movies) series=\(counts.series) collections=\(counts.collections ?? 0) actors=\(counts.actors) directors=\(counts.directors ?? 0) dualRoles=\(counts.dualRoles ?? 0) indexedBeforeSync=\(old.count) added=\(plan.added) removed=\(plan.removed.count) postersPending=\(plan.images.count)")
        return plan
    }

    nonisolated private struct Changes: Sendable {
        let reconciled: Date
        var confirmed = [String: SpotlightCatalog.Record]()
        var removed: [String] = []
        var text: [SpotlightCatalog.Entry] = []
        var images: [SpotlightCatalog.Entry] = []
        var statistics = Statistics()
        var artworkKeys = Set<String>()
        var added = 0
    }

    @concurrent private static func changes(_ entries: [String: SpotlightCatalog.Entry],
                                            old: [String: SpotlightCatalog.Record], force: Bool,
                                            incremental: Set<UUID>, reconciled: Date) async throws -> Changes {
        var plan = Changes(reconciled: reconciled)
        plan.confirmed.reserveCapacity(entries.count)
        let expiration = Date().addingTimeInterval(SpotlightCatalog.Entry.lifetime)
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
            let version = entry.version
            if !force || incremental.contains(entry.route.source),
               let record, record.version == version, !renew || entry.keepPoster {
                plan.confirmed[id] = record
                continue
            }
            plan.confirmed[id] = .init(version: version, expiration: entry.isUpdate ? record?.expiration ?? expiration : expiration,
                                       hasOriginal: entry.hasOriginal)
            plan.text.append(entry)
        }
        plan.images += photos
        return plan
    }

    struct Delivery {
        let revision: String
        let total: Int
        let grouped: Bool
        var limit: Int

        init(_ page: SpotlightServer.Page) {
            revision = page.revision
            total = page.total
            grouped = page.groupedCast == true
            let advertised = page.imageBatchLimit ?? 0
            limit = advertised > 0 ? min(advertised, SpotlightServer.Batch.maximum) : SpotlightServer.Batch.legacyLimit
        }
    }

}
#endif
