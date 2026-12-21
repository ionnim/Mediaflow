import Foundation

extension HomeRowType {
    var isPlaybackRow: Bool { self == .continueWatching || self == .nextUp }
}

/// Identity of a visible Home subscription. Neither credentials nor addresses are
/// SwiftUI task IDs. A replaced secondary can have the same server and user IDs.
struct HomePlaybackBinding: Equatable {
    let model: ObjectIdentifier
    let sessions: [ObjectIdentifier]
    let participants: UInt64
    let routes: UInt64
    let credential: UInt64
    let route: ServerRoute?
    let routeGeneration: UInt64
    let plan: [HomeRowType]
    let merged: Bool
    let rewatching: Bool

    init?(_ vm: HomeViewModel, dependencies: DependencyContainer) {
        let registry = dependencies.sessionRegistry
        plan = vm.playbackPlan.map(\.type)
        guard !plan.isEmpty, registry.participants.count == vm.sources.count,
              zip(registry.participants, vm.sources).allSatisfy({ session, source in
                  session.server?.id == source.serverID && session.userID == source.userID
              }) else { return nil }
        model = ObjectIdentifier(vm)
        sessions = registry.participants.map(ObjectIdentifier.init)
        participants = registry.participantsRevision
        routes = registry.routesRevision
        credential = dependencies.jellyfinCredentialGeneration
        route = dependencies.activeJellyfinRoute
        routeGeneration = dependencies.routeGeneration
        merged = vm.mergesNextUp
        rewatching = HomeRowConfig.enableRewatchingNextUp(scope: vm.homeScope)
    }
}

/// One coalescing window for all participants. A later edge cancels a read already
/// on the wire, but cannot push the start of a pending window back indefinitely.
final class HomePlaybackMonitor {
    private var waiting = false
    private var work: Task<Void, Never>?
    private var changes: [String: Set<String>] = [:]
    private let vm: HomeViewModel
    private let current: () -> Bool

    init(_ vm: HomeViewModel, current: @escaping () -> Bool) {
        self.vm = vm
        self.current = current
    }

    func submit(_ signal: JellyfinUserDataSocket.Signal, serverID: String) {
        guard current() else { return }
        if case .changed(let ids) = signal {
            changes[serverID, default: []].formUnion(ids)
        }
        guard !waiting else { return }
        work?.cancel()
        waiting = true
        work = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            waiting = false
            guard current() else { return }
            let complete = await vm.refreshPlaybackRows(changes: changes, current: current)
            guard !Task.isCancelled, current() else { return }
            if !complete {
                // A notification can coincide with a transient HTTP failure or a local reload.
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, current() else { return }
                _ = await vm.refreshPlaybackRows(changes: changes, current: current)
            }
            if !Task.isCancelled { changes.removeAll() }
        }
    }

    func stop() { work?.cancel() }
}

extension HomeViewModel {
    var playbackPlan: [RowFetch] {
        plannedRows(from: rowConfigs).filter { $0.type.isPlaybackRow }
    }

    func observePlayback(_ binding: HomePlaybackBinding, dependencies: DependencyContainer) async {
        let current: @MainActor () -> Bool = {
            !self.isHidden && HomePlaybackBinding(self, dependencies: dependencies) == binding
        }
        guard !Task.isCancelled, current() else { return }
        let monitor = HomePlaybackMonitor(self, current: current)
        defer { monitor.stop() }
        await withTaskGroup(of: Void.self) { group in
            for (session, source) in zip(dependencies.sessionRegistry.participants, sources) {
                let client = session.client
                group.addTask {
                    await JellyfinUserDataSocket.follow(client: client, userID: source.userID,
                                                        current: current) { signal in
                        monitor.submit(signal, serverID: source.serverID)
                    }
                }
            }
        }
    }

    /// The normal freshness gate still owns full reloads. A socket attach also
    /// covers short gaps inside that gate's 60s window, including the first handshake.
    @discardableResult
    func refreshPlaybackRows(changes: [String: Set<String>] = [:], current: () -> Bool = { true }) async -> Bool {
        let plan = playbackPlan
        guard !plan.isEmpty, !isHidden, !Task.isCancelled, current() else { return false }
        let generation = loadGeneration
        playbackRead += 1
        let read = playbackRead
        var succeeded = true
        var changed = false
        // A reconnect has no item list. Include old tiles so copies of items that
        // disappeared during the gap can be cleared on the other shelves too.
        var unresolved = changes
        for item in rows.filter({ $0.type.isPlaybackRow }).flatMap(\.items) {
            unresolved[item.serverID ?? serverID, default: []].insert(JellyfinUserDataMessage.normalized(item.id))
        }
        let started = ContinuousClock.now
        await withTaskGroup(of: RowResult.self) { group in
            for entry in plan {
                group.addTask { await self.fetch(entry, keepMissingSources: true) }
            }
            #if os(iOS) || os(tvOS)
            if surface == .mobileHome && mobileHomeOptions.contains(where: {
                $0.section == .recentlyWatched && $0.isEnabled
            }) {
                group.addTask {
                    guard let watched = await self.loadRecentlyWatched(live: true) else { return .empty }
                    return .recentlyWatched(watched)
                }
            }
            #endif
            for await result in group {
                guard !Task.isCancelled, !isHidden, current(), read == playbackRead,
                      generation == loadGeneration else {
                    succeeded = false
                    group.cancelAll()
                    return
                }
                if case .empty = result {
                    succeeded = false
                    continue
                }
                noteHomeResponse()
                switch result {
                case .media(let row):
                    playbackWrites[row.id] = read
                    for item in row.items where item.userData != nil {
                        unresolved[item.serverID ?? serverID]?.remove(JellyfinUserDataMessage.normalized(item.id))
                    }
                    if let index = rows.firstIndex(where: { $0.id == row.id }) {
                        if rows[index].items != row.items || rows[index].nextEpisodes != row.nextEpisodes {
                            rows[index] = row
                            changed = true
                        }
                    } else {
                        rows.append(row)
                        changed = true
                    }
                    changed = patchRelatedCards(row.items) || changed
                case .emptied(let id, _):
                    playbackWrites[id] = read
                    if rows.contains(where: { $0.id == id }) {
                        rows.removeAll { $0.id == id }
                        changed = true
                    }
                #if os(iOS) || os(tvOS)
                case .recentlyWatched(let items):
                    playbackWrites[Self.watchedCacheKey] = read
                    if recentlyWatched != items {
                        recentlyWatched = items
                        FilterCache.shared.setHomeFilterItems(items, filterKey: Self.watchedCacheKey, identity: feedIdentity)
                    }
                #endif
                default: succeeded = false
                }
            }
        }
        guard !Task.isCancelled, !isHidden, current(), read == playbackRead,
              generation == loadGeneration else { return false }
        // Completed or manually cleared items no longer have an Items/Resume DTO.
        // Re-read only the copies that are actually painted elsewhere on Home.
        for source in sources {
            guard let ids = unresolved[source.serverID], !ids.isEmpty else { continue }
            let related = relatedIDs(source: source, changed: ids)
            guard !related.isEmpty else { continue }
            var query = ItemQuery(ids: Array(related), fields: JellyfinEndpoint.homeRowFields)
            query.bypassesResponseCache = true
            let result = try? await source.libraryService.getItems(userID: source.userID, query: query)
            guard !Task.isCancelled, !isHidden, current(), read == playbackRead,
                  generation == loadGeneration else { return false }
            if let result {
                changed = patchRelatedCards(result.items.map { $0.stamped(serverID: source.serverID) }) || changed
            } else {
                succeeded = false
            }
        }
        if changed {
            FilterCache.shared.setHomeFeed(rows, libraries: myMediaLibraries, identity: feedIdentity, key: feedKey)
            LogTap.shared.note("[HomeResume] updated in \(started.duration(to: .now))")
        }
        return succeeded
    }

    private func relatedIDs(source: HomeSource, changed: Set<String>) -> Set<String> {
        var cards = heroItems + rows.filter { !$0.type.isPlaybackRow }.flatMap(\.items)
        #if os(iOS) || os(tvOS)
        cards += recommendedMovies ?? []
        #endif
        return Set(cards.compactMap { item in
            guard (item.serverID ?? serverID) == source.serverID,
                  changed.contains(JellyfinUserDataMessage.normalized(item.id)) else { return nil }
            return item.id
        })
    }

    func reconcilePlaybackCards() {
        _ = patchRelatedCards(rows.filter { $0.type.isPlaybackRow }.flatMap(\.items), clearPending: false)
    }

    private func patchRelatedCards(_ fresh: [JellyfinItem], clearPending: Bool = true) -> Bool {
        var data: [PositionKey: UserItemData] = [:]
        for item in fresh {
            let key = PositionKey(serverID: item.serverID ?? serverID, itemID: item.id)
            if let state = item.userData {
                data[key] = state
                if clearPending { pendingPositions[key] = nil }
            }
        }
        guard !data.isEmpty else { return false }
        func patched(_ items: [JellyfinItem]) -> [JellyfinItem]? {
            var result = items
            for (index, item) in items.enumerated() {
                let key = PositionKey(serverID: item.serverID ?? serverID, itemID: item.id)
                if let state = data[key], item.userData != state { result[index].userData = state }
            }
            return result == items ? nil : result
        }
        var changed = false
        for index in rows.indices where !rows[index].type.isPlaybackRow {
            if let items = patched(rows[index].items) {
                rows[index].items = items
                changed = true
            }
        }
        if let items = patched(heroItems) { heroItems = items }
        #if os(iOS) || os(tvOS)
        if let items = patched(recommendedMovies ?? []) { recommendedMovies = items }
        #endif
        return changed
    }

    /// Resolve at activation, including when a remote press began before the update.
    func currentPlaybackItem(_ item: JellyfinItem) -> JellyfinItem? {
        let origin = item.serverID ?? serverID
        guard sources.contains(where: { $0.serverID == origin }) else { return nil }
        return rows.lazy.filter { $0.type.isPlaybackRow }
            .compactMap { $0.items.first { $0.id == item.id && ($0.serverID ?? self.serverID) == origin } }.first
    }
}
