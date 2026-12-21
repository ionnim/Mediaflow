import Foundation

/// Only undelivered VOD positions live here. A session endpoint cannot be replayed after
/// reconnecting because a late PlaybackStopped would also stop the new Now Playing session.
@MainActor
final class StreamingProgressStore {
    struct Key: Hashable, Codable, Sendable {
        let profile: ProfileKey
        let itemID: String
    }

    struct Entry: Codable, Sendable {
        let id: UUID
        let key: Key
        let seriesID: String?
        let reportedTicks: Int64
        let position: Int64
        let finished: Bool
        let date: Date

        func wins(over server: UserItemData) -> Bool {
            let local = DownloadLocalProgress(positionTicks: position, played: finished, lastPlayed: date)
            return DownloadProgressSync.decide(local: local, server: server) == .push
        }
    }

    private let defaults: UserDefaults
    private let storageKey = "mediaflow.pendingStreamingProgress.v1"
    private let route: (ProfileKey) -> (any UserItemDataServing)?
    private var pending: [Key: Entry] = [:]
    private var sending: Set<UUID> = []
    private var syncing = false
    private var retry: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, route: @escaping (ProfileKey) -> (any UserItemDataServing)?) {
        self.defaults = defaults
        self.route = route
        if let data = defaults.data(forKey: storageKey),
           let entries = try? JSONDecoder().decode([Entry].self, from: data) {
            for entry in entries { pending[entry.key] = entry }
        }
    }

    private func persist() {
        if pending.isEmpty {
            defaults.removeObject(forKey: storageKey)
            retry?.cancel()
            retry = nil
        } else if let data = try? JSONEncoder().encode(Array(pending.values)) {
            defaults.set(data, forKey: storageKey)
        }
    }

    func discard(serverID: String, userID: String? = nil, itemID: String? = nil) {
        let count = pending.count
        pending = pending.filter { key, _ in
            key.profile.serverID != serverID || (userID != nil && key.profile.userID != userID)
                || (itemID != nil && key.itemID != itemID)
        }
        if pending.count != count { persist() }
    }

    func reset() {
        pending.removeAll()
        persist()
    }

    /// Save before the first await. Repeated paused heartbeats must not move the watch date forward.
    @discardableResult
    func save(item: JellyfinItem, profile: ProfileKey, ticks: Int64, sendingReport: Bool, now: Date = Date()) -> Entry {
        let key = Key(profile: profile, itemID: item.id)
        let date = pending[key].flatMap { $0.reportedTicks == ticks ? $0.date : nil } ?? now
        let entry = Entry(id: UUID(), key: key, seriesID: item.seriesId, reportedTicks: ticks,
                          position: item.resumeTicks(afterStopAt: ticks), finished: item.isFinished(byStopAt: ticks),
                          date: date)
        pending[key] = entry
        if sendingReport { sending.insert(entry.id) }
        persist()
        if !sendingReport { scheduleRetry() }
        return entry
    }

    /// An older request finishing after a seek or a stop must never acknowledge the new position.
    @discardableResult
    func complete(_ entry: Entry, success: Bool) -> Bool {
        sending.remove(entry.id)
        guard pending[entry.key]?.id == entry.id else { return false }
        if success {
            pending.removeValue(forKey: entry.key)
            persist()
        } else {
            scheduleRetry()
        }
        return true
    }

    /// Always query fresh user data, even when the card shows zero. Let a deliberately rewound
    /// position win by date. A saved stop can also finish while this read is in flight.
    func latest(for item: JellyfinItem, profile: ProfileKey) async -> UserItemData? {
        let key = Key(profile: profile, itemID: item.id)
        let atLaunch = pending[key]
        let server = await userData(for: key)
        guard !Task.isCancelled else { return nil }
        if server != nil { syncIfNeeded() }
        guard let entry = pending[key] ?? atLaunch else { return server }
        if let server, !entry.wins(over: server) { return server }
        var copy = item
        copy.userData = server ?? item.userData
        copy.setResumePosition(entry.reportedTicks)
        return copy.userData
    }

    private func userData(for key: Key) async -> UserItemData? {
        guard let service = route(key.profile) else { return nil }
        // A route gate may still be waiting for connectivity and ignore cancellation. Opening
        // a card should stop waiting at the deadline even then.
        let (values, sender) = AsyncStream<UserItemData>.makeStream()
        let request = Task {
            if let data = try? await service.userData(itemID: key.itemID, userID: key.profile.userID) {
                sender.yield(data)
            }
            sender.finish()
        }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(2))
            sender.finish()
        }
        defer {
            request.cancel()
            timeout.cancel()
        }
        var iterator = values.makeAsyncIterator()
        return await iterator.next()
    }

    private func scheduleRetry() {
        guard retry == nil, !pending.isEmpty else { return }
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            self?.retry = nil
            await self?.sync()
        }
    }

    func syncIfNeeded() {
        guard !pending.isEmpty, !syncing else { return }
        Task { [weak self] in await self?.sync() }
    }

    func sync() async {
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }
        for entry in Array(pending.values) {
            let key = entry.key
            guard pending[key]?.id == entry.id, !sending.contains(entry.id),
                  let service = route(key.profile) else { continue }
            do {
                let server = try await service.userData(itemID: key.itemID, userID: key.profile.userID)
                guard pending[key]?.id == entry.id, route(key.profile) != nil, !Task.isCancelled else { continue }
                if entry.wins(over: server),
                   entry.position != (server.playbackPositionTicks ?? 0) || (entry.finished && server.played != true) {
                    try await service.updateUserData(itemID: key.itemID, userID: key.profile.userID,
                                                     positionTicks: entry.position, played: entry.finished || server.played == true,
                                                     lastPlayed: entry.date)
                    guard complete(entry, success: true) else { continue }
                    PlaybackProgressKey.notify(itemID: key.itemID, ticks: entry.reportedTicks, seriesID: entry.seriesID,
                                               serverID: key.profile.serverID, userID: key.profile.userID)
                    TopShelfRefresher.invalidate()
                } else {
                    complete(entry, success: true)
                }
            } catch {
                scheduleRetry()
            }
        }
    }
}
