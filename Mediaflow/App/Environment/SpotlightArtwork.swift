#if !os(tvOS)
import Foundation

extension SpotlightServer.Batch: ReportsRetryAfter {}
extension SpotlightPoster: ReportsRetryAfter {}

extension SpotlightLibrary {
    private enum ArtworkResult: Sendable {
        case loaded(SpotlightCatalog.Entry), missing(String?), unavailable, throttled(TimeInterval?)
    }

    private struct Reply: Sendable {
        var results: [ArtworkResult] = []
        var stale = false
        var smaller = false
        var direct = false
    }

    private func confirmArtworkAccess(_ sources: [Source]) async throws {
        if verifyBeforeArtwork {
            verifyBeforeArtwork = false
            for source in sources {
                guard try await validate(source) else { throw CancellationError() }
            }
        }
        try Task.checkCancellation()
        guard sources.allSatisfy({ isCurrent($0) }) else { throw CancellationError() }
    }

    /// Keep a durable row until the corresponding write has completed. Never
    /// let the next catalog pass cancel healthy artwork work in the same scope.
    func addPosters(_ entries: [SpotlightCatalog.Entry], sources: [Source],
                    deliveries: [UUID: Delivery]) async throws {
        var written = 0, missing = 0
        let now = Date()
        var unavailable = checkpoint?.unavailable?.filter { $0.value > now } ?? [:]
        let due = entries.filter { entry in
            guard let key = entry.artworkKey, unavailable[key] != nil else { return true }
            missing += 1
            return false
        }
        var stale = false, throttled = false, temporary = false
        var retryAfter: TimeInterval?
        var blocked = Set<UUID>()
        var plugins = deliveries
        var batch = [SpotlightCatalog.Entry]()
        let groups = [false, true].flatMap { portrait in
            sources.map { source in
                (source, due.filter { $0.route.source == source.grant.id && ($0.route.kind == .person) == portrait })
            }
        }
        // Keep a small mixed catalog in a single request, preserving poster-first order.
        let queues = sources.count == 1 ? [(sources[0], groups.flatMap(\.1))] : groups
        for (source, group) in queues where !group.isEmpty {
            let key = source.grant.id
            var remaining = group[...]
            var failures = 0
            while !remaining.isEmpty && !blocked.contains(key) {
                try await waitForIdle()
                try await confirmArtworkAccess(sources)
                let replies: [Reply]
                if let delivery = plugins[key], let plugin = source.plugin {
                    let limit = delivery.limit
                    let dual = limit > SpotlightServer.Batch.legacyLimit && remaining.count >= 2 * limit
                        && !temporary && !throttled && allowsParallelImages()
                    let first = Array(remaining.prefix(limit))
                    if dual {
                        let second = Array(remaining.dropFirst(limit).prefix(limit))
                        async let a = loadBatch(first, plugin: plugin, revision: delivery.revision, source: source, paired: false)
                        async let b = loadBatch(second, plugin: plugin, revision: delivery.revision, source: source, paired: false)
                        replies = try await [a, b]
                    } else {
                        replies = [try await loadBatch(first, plugin: plugin, revision: delivery.revision, source: source, paired: true)]
                    }
                    // If just one request failed, preserve the successful sibling, including
                    // its cache hits. Retry only the rejected IDs on the smaller/direct path.
                    var rejected = [SpotlightCatalog.Entry]()
                    for reply in replies {
                        let chunk = remaining.prefix(limit)
                        if reply.smaller || reply.direct { rejected.append(contentsOf: chunk) }
                        remaining = remaining.dropFirst(chunk.count)
                        if reply.smaller { plugins[key]?.limit = SpotlightServer.Batch.legacyLimit; temporary = true }
                        if reply.direct { plugins[key] = nil }
                    }
                    if !rejected.isEmpty { remaining = (rejected + remaining)[...] }
                } else {
                    let first = remaining.removeFirst()
                    let second = remaining.popFirst()
                    async let a = loadPoster(first, sources: [source])
                    async let b = loadPoster(second, sources: [source])
                    let pair = await [a, b]
                    replies = [Reply(results: second == nil ? [pair[0]] : pair)]
                }
                try await confirmArtworkAccess(sources)
                for reply in replies {
                    if reply.stale {
                        // A new snapshot may have removed any credit from this source.
                        guard try await validate(source) else { return }
                        stale = true
                        lastRefresh = nil
                        blocked.insert(key)
                        batch.removeAll { $0.route.source == key }
                        break
                    }
                    for result in reply.results {
                        switch result {
                        case .loaded(let image):
                            failures = 0
                            batch.append(image)
                        case .missing(let key):
                            missing += 1
                            if let key { unavailable[key] = Date(timeIntervalSinceNow: 3600) }
                        case .unavailable:
                            failures += 1
                            temporary = true
                            if failures >= 3 { blocked.insert(key) }
                        case .throttled(let seconds):
                            throttled = true
                            if let seconds { retryAfter = max(retryAfter ?? 0, seconds) }
                            blocked.insert(key)
                        }
                    }
                }
                while !batch.isEmpty && (batch.count >= 24 || remaining.isEmpty || blocked.contains(key)) {
                    let chunk = Array(batch.prefix(SpotlightServer.Batch.maximum))
                    try await waitForIdle()
                    try await confirmArtworkAccess(sources)
                    do { try await index.write(chunk) }
                    catch is CancellationError { throw CancellationError() }
                    catch {
                        guard !Task.isCancelled else { return }
                        scheduleRetry(sources, pause: .index)
                        return
                    }
                    guard var state = checkpoint else { throw CancellationError() }
                    for entry in chunk { state.stats.wroteImage(entry) }
                    state.pending = max(0, state.pending - chunk.count)
                    state.unavailable = unavailable.isEmpty ? nil : unavailable
                    state.token = await index.lastCommit() ?? state.token
                    await snapshots?.commit(state, images: chunk)
                    try Task.checkCancellation()
                    guard sources.allSatisfy({ isCurrent($0) }) else { throw CancellationError() }
                    checkpoint = state
                    statistics = state.stats
                    written += chunk.count
                    batch.removeFirst(chunk.count)
                }
            }
        }
        checkpoint?.unavailable = unavailable.isEmpty ? nil : unavailable
        let pending = entries.count - written
        if pending > 0 {
            if stale {
                scheduleRetry(sources, after: retryAfter, pause: .server)
            } else if pending == missing {
                scheduleRetry(sources, after: unavailable.values.min()?.timeIntervalSinceNow ?? 3600, pause: .unavailable)
            } else {
                scheduleRetry(sources, after: retryAfter, pause: throttled ? .server : .retry)
            }
        }
        LogTap.shared.note("[Spotlight] postersSent=\(written) pendingAtStart=\(entries.count) deferred=\(pending) missing=\(missing) stale=\(stale) throttled=\(throttled)")
    }

    static func isTemporary(_ error: APIError) -> Bool {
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
                           revision: String, source: Source, paired: Bool) async throws -> Reply {
        var reply = Reply()
        var missing = [SpotlightCatalog.Entry]()
        for entry in entries {
            try await waitForIdle()
            guard isCurrent(source) else { throw CancellationError() }
            if let local = await localArtwork(entry, source: source) { reply.results.append(.loaded(local)) }
            else { missing.append(entry) }
        }
        guard !missing.isEmpty else { return reply }
        try await waitForIdle()
        guard isCurrent(source) else { throw CancellationError() }
        let request = SpotlightServer.Batch(revision: revision, ids: missing.map(\.route.itemID))
        let frames: [String: Data]
        do {
            frames = try request.frames(try await plugin.pictures(request))
        } catch let error as APIError where error.isUnauthorized {
            if !Task.isCancelled, isCurrent(source) { disable(source.profile) }
            throw CancellationError()
        } catch APIError.httpError(409, _) {
            return Reply(stale: true)
        } catch let limit as HTTPRateLimit {
            reply.results.append(.throttled(limit.delay))
            return reply
        } catch APIError.httpError(429, _) {
            reply.results.append(.throttled(nil))
            return reply
        } catch is CancellationError {
            throw CancellationError()
        } catch where entries.count > SpotlightServer.Batch.legacyLimit && Self.retrySmaller(error) {
            return Reply(smaller: true)
        } catch let error as APIError where Self.isTemporary(error) {
            reply.results.append(.unavailable)
            return reply
        } catch {
            return Reply(direct: true)
        }

        // Decode every usable frame first. A failed fallback can only delay
        // another missing derivative, never a valid photo in the same response.
        var fallback = [SpotlightCatalog.Entry]()
        var remaining = missing[...]
        while let first = remaining.popFirst() {
            try await waitForIdle()
            guard isCurrent(source) else { throw CancellationError() }
            let second = paired ? remaining.popFirst() : nil
            async let one = Self.decode(first, frames)
            async let two = Self.decode(second, frames)
            let pair = await [one, two]
            for (entry, image) in zip([first, second], pair) {
                guard let entry else { continue }
                if let image { reply.results.append(.loaded(image)) } else { fallback.append(entry) }
            }
        }
        for entry in fallback {
            try await waitForIdle()
            let result = await loadPoster(entry, sources: [source], checkedCache: true)
            reply.results.append(result)
            if case .throttled = result { break }
            if case .unavailable = result { break }
        }
        return reply
    }

    nonisolated private static func decode(_ entry: SpotlightCatalog.Entry?,
                                           _ frames: [String: Data]) async -> SpotlightCatalog.Entry? {
        guard var entry, let frame = frames[entry.route.itemID],
              let bytes = await SpotlightPoster.thumbnail(frame, portrait: entry.route.kind == .person) else { return nil }
        entry.thumbnail = bytes
        return entry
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
              isCurrent(source) else { return .missing(nil) }
        if !checkedCache, let local = await localArtwork(entry, source: source) { return .loaded(local) }
        guard !Task.isCancelled, isCurrent(source), let fetch = source.poster else { return .missing(entry.artworkKey) }
        do {
            guard let bytes = try await fetch(.init(itemID: entry.route.itemID, tag: tag,
                                                     portrait: entry.route.kind == .person)) else { return .missing(entry.artworkKey) }
            entry.thumbnail = bytes
            return .loaded(entry)
        } catch let error as APIError where error.isUnauthorized {
            if !Task.isCancelled, isCurrent(source) {
                disable(source.profile)
            }
        } catch let limit as HTTPRateLimit {
            return .throttled(limit.delay)
        } catch let error as APIError {
            // Defer this server until the next refresh after throttling or a run of
            // transient failures. An individual missing portrait is not an outage.
            switch error {
            case .httpError(429, _): return .throttled(nil)
            default:
                if Self.isTemporary(error) { return .unavailable }
            }
        } catch {
            return .unavailable
        }
        return .missing(entry.artworkKey)
    }
}
#endif
