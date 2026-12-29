#if !os(tvOS)
import Foundation

extension WidgetSession {
    func streams(_ viewer: JellyfinUser) async throws -> ShelfSnapshot {
        guard viewer.policy?.isAdministrator == true else {
            return .init(owner: owner, kind: .streams, status: .restricted)
        }
        let sessions = try await statistics.liveStreams(for: viewer)
        let received = Date.now
        if sessions.isEmpty {
            // A server can contain folders without a single playable title.
            guard let count = try await statistics.visibleCount([.movie, .episode, .video, .tvChannel])
            else { throw StatisticsServiceError.sourceUnavailable }
            if count == 0 { return .init(owner: owner, kind: .streams, date: received, status: .emptyLibrary) }
        }
        let extra: [String: Int]
        if sessions.allSatisfy({ $0.bitrate != nil }) {
            extra = [:]
        } else if background != nil {
            // An optional bitrate probe may lag behind a successful /Sessions.
            // A timeout leaves the rate unknown. A denial must still propagate.
            let service = statistics
            let result = await Deadline.race(.seconds(5)) { () -> Result<[String: Int], Error> in
                do { return .success(try await service.missingLiveBitrates(for: sessions, viewer: viewer)) }
                catch { return .failure(error) }
            }
            extra = try result?.get() ?? [:]
        } else {
            extra = try await statistics.missingLiveBitrates(for: sessions, viewer: viewer)
        }
        let stats = ShelfSnapshot.Streams(
            directPlay: sessions.count { $0.method == .directPlay },
            directStream: sessions.count { $0.method == .directStream },
            transcode: sessions.count { $0.method == .transcode },
            rates: sessions.map { ($0.bitrate ?? extra[$0.id], $0.bitrateIsSource) })
        var snapshot = ShelfSnapshot(owner: owner, kind: .streams, date: received, streams: stats)
        snapshot.cards = sessions.prefix(3).enumerated().map { index, session in
            let status = session.paused.map { $0 ? "Пауза" : "Идёт" } ?? "—"
            return .init(id: String(index), title: String(session.title.prefix(100)),
                         detail: status + " · " + session.method.title)
        }
        return snapshot
    }

    func visibleLibrary() async throws -> ShelfSnapshot.Library {
        let service = statistics
        var library = ShelfSnapshot.Library()
        var networkFailure: Error?
        for type in [ItemType.movie, .series, .episode] {
            guard isCurrent, !Task.isCancelled else { throw CancellationError() }
            do {
                let count = try await service.visibleCount([type])
                switch type {
                case .movie: library.movies = count
                case .series: library.series = count
                case .episode: library.episodes = count
                default: break
                }
            } catch {
                switch WidgetRefreshFailure(error) {
                case .denied: throw error
                case .temporary: networkFailure = error
                case .unavailable: break
                }
            }
        }
        guard isCurrent, !Task.isCancelled else { throw CancellationError() }
        if !library.hasCounts, let networkFailure { throw networkFailure }
        return library
    }

    /// The app's metadata scan can visit 20,000 items. Keep its size separately from lightweight
    /// profile-scoped counts. A partial scan is only a lower bound, never total disk usage.
    func libraries(_ kinds: Set<ShelfKind>, viewer: JellyfinUser) async throws {
        var library = try await visibleLibrary()
        if kinds.contains(.libraries) {
            let status: ShelfSnapshot.Status = library.hasCounts ? .ready : .unavailable
            publish(.init(owner: owner, kind: .libraries, status: status, library: library))
        }
        guard kinds.contains(.storage), isCurrent, !Task.isCancelled else { return }
        if viewer.policy?.isAdministrator == true, background != nil {
            // Never scan the whole server during an app refresh. Keep a matching
            // measurement with its original date, otherwise show only verified counts.
            if let prior = widgetAccess.storage()?.read(.storage), prior.owner == owner,
               prior.status == .ready, prior.library?.bytes != nil,
               prior.library?.matchesVideoCounts(library) == true { return }
        } else if viewer.policy?.isAdministrator == true {
            if let recent = widgetAccess.storage()?.read(.storage), recent.owner == owner,
               recent.status == .ready, recent.library?.bytes != nil, recent.stale > .now,
               recent.library?.matchesVideoCounts(library) == true {
                return
            }
            do {
                let result = try await statistics.librarySnapshot()
                library.partial = !result.complete || result.unknownSizes > 0
                if !library.partial || result.knownBytes > 0 { library.bytes = result.knownBytes }
            } catch {
                if WidgetRefreshFailure(error) == .denied { throw error }
                // Only reuse a previous size if the verified counts still match. Leave
                // its original timestamp intact, even after several failed scans.
                if WidgetRefreshFailure(error) == .temporary, viewer.policy == app.activeUser?.policy,
                   var prior = widgetAccess.storage()?.read(.storage), prior.owner == owner,
                   prior.status == .ready, prior.library?.bytes != nil, prior.library?.matchesVideoCounts(library) == true {
                    prior.refreshFailed = true
                    publish(prior)
                    return
                }
            }
        }
        let status: ShelfSnapshot.Status = library.hasCounts || library.bytes != nil ? .ready : .unavailable
        publish(.init(owner: owner, kind: .storage, status: status, library: library))
    }
}
#endif
