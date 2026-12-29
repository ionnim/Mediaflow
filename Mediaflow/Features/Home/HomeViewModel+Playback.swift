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

@MainActor
final class HomePlaybackMonitor {
    private var queues: [String: UserDataRefreshQueue] = [:]
    private let vm: HomeViewModel
    private let current: @MainActor () -> Bool

    init(_ vm: HomeViewModel, current: @escaping @MainActor () -> Bool) {
        self.vm = vm
        self.current = current
    }

    func submit(_ signal: JellyfinUserDataSocket.Signal, serverID: String) {
        guard current(), vm.sources.contains(where: { $0.serverID == serverID }) else { return }
        if queues[serverID] == nil {
            queues[serverID] = UserDataRefreshQueue { [vm, current] ids in
                guard current() else { return true }
                return await vm.refreshPlaybackRows(changes: [serverID: ids], current: current)
            }
        }
        queues[serverID]?.submit(signal)
    }

    func stop() {
        for queue in queues.values { queue.stop() }
        queues.removeAll()
    }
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
                guard let key = UserDataBinding(session, dependencies) else { continue }
                group.addTask {
                    await session.userDataFeed.follow(key, session: session, dependencies: dependencies) { signal in
                        monitor.submit(signal, serverID: source.serverID)
                    }
                }
            }
        }
    }

    func resetPlaybackResponses() {
        playbackReads.removeAll()
        playbackWrites.removeAll()
        playbackRows.removeAll()
        #if os(iOS) || os(tvOS)
        playbackHistory.removeAll()
        #endif
    }

    func mergedPlaybackRow(_ slices: [HomeRowData], type: HomeRowType) -> HomeRowData {
        if type == .continueWatching, mergesNextUp { return HomeMerger.combinedPlayback(slices) }
        let items = HomeMerger.merge(slices.map(\.items), type: type, mergedContinueWatching: mergesNextUp)
        return HomeRowData(type: type, items: items, serverID: slices.count == 1 ? slices.first?.serverID : nil,
                           nextEpisodes: type == .nextUp ? HomeMerger.nextEpisodes(in: slices) : nil)
    }

    /// Fall back to the painted slice only until that source has answered once.
    /// The unmerged responses retain lower-ranked copies and Next Up dates.
    func installPlaybackRows(_ responses: [HomeRowData]) -> Bool {
        guard let first = responses.first else { return false }
        let id = first.id
        for response in responses {
            guard let server = response.serverID else { continue }
            playbackRows[id, default: [:]][server] = response
        }
        let previous = rows.first { $0.id == id }
        let slices = sources.compactMap { source -> HomeRowData? in
            if var slice = playbackRows[id]?[source.serverID] {
                slice.items = DroppedSeriesStore.filter(slice.items, serverID: source.serverID, scope: homeScope)
                return slice
            }
            guard let previous else { return nil }
            let items = previous.items.filter { ($0.serverID ?? serverID) == source.serverID }
            return HomeRowData(type: first.type, items: items, serverID: source.serverID, nextEpisodes: previous.nextEpisodes)
        }
        let row = mergedPlaybackRow(slices, type: first.type)
        if row.items.isEmpty {
            guard previous != nil else { return false }
            rows.removeAll { $0.id == id }
        } else if let index = rows.firstIndex(where: { $0.id == id }) {
            guard rows[index].items != row.items || rows[index].nextEpisodes != row.nextEpisodes else { return false }
            rows[index] = row
        } else {
            rows.append(row)
        }
        return true
    }

    /// An empty dictionary is an explicit catch-up of every participant. An empty
    /// set for one server is just that server's handshake or fallback read.
    @discardableResult
    func refreshPlaybackRows(changes: [String: Set<String>] = [:],
                             current: @escaping @MainActor () -> Bool = { true }) async -> Bool {
        let targets = sources.filter { changes.isEmpty || changes[$0.serverID] != nil }
        guard !targets.isEmpty, !playbackPlan.isEmpty, !isHidden, !Task.isCancelled, current() else { return false }
        return await withTaskGroup(of: Bool.self) { group in
            for source in targets {
                let ids = changes[source.serverID] ?? []
                group.addTask { await self.refreshPlayback(source, ids: ids, current: current) }
            }
            var success = true
            for await result in group where !result { success = false }
            return success
        }
    }

    private func refreshPlayback(_ source: HomeSource, ids: Set<String>, current: @MainActor () -> Bool) async -> Bool {
        guard current(), !isHidden, !Task.isCancelled else { return false }
        let origin = source.serverID
        let generation = loadGeneration
        playbackRead += 1
        let read = playbackRead
        playbackReads[origin] = read
        func valid() -> Bool {
            !Task.isCancelled && !isHidden && current() && generation == loadGeneration && playbackReads[origin] == read
        }
        var succeeded = true
        var changed = false
        var unresolved = ids
        for item in rows.filter({ $0.type.isPlaybackRow }).flatMap(\.items) where (item.serverID ?? serverID) == origin {
            unresolved.insert(JellyfinUserDataMessage.normalized(item.id))
        }
        let started = ContinuousClock.now
        let deadline = secondaryDeadline
        await withTaskGroup(of: RowResult.self) { group in
            for entry in playbackPlan {
                group.addTask {
                    let result = await SourceFanOut.collect([source], deadline: deadline, limitActive: true) { source in
                        try await self.loadRow(config: entry.config, source: source)
                    }
                    if case .failed(unauthorized: true) = result.first { return .unauthorizedSource }
                    guard case .value(let row?) = result.first else { return .empty }
                    return .playback([row])
                }
            }
            #if os(iOS) || os(tvOS)
            if surface == .mobileHome && mobileHomeOptions.contains(where: {
                $0.section == .recentlyWatched && $0.isEnabled
            }) {
                group.addTask {
                    let response = await self.historyResponses(source: source, live: true)
                    return response.isEmpty ? .empty : .recentlyWatched(response)
                }
            }
            #endif
            for await result in group {
                guard valid() else { group.cancelAll(); return }
                switch result {
                case .playback(let responses):
                    guard let row = responses.first else { continue }
                    noteHomeResponse()
                    playbackWrites[row.id, default: [:]][origin] = read
                    for item in row.items where item.userData != nil {
                        unresolved.remove(JellyfinUserDataMessage.normalized(item.id))
                    }
                    changed = installPlaybackRows(responses) || changed
                    changed = patchRelatedCards(row.items) || changed
                #if os(iOS) || os(tvOS)
                case .recentlyWatched(let answers):
                    playbackWrites[Self.watchedCacheKey, default: [:]][origin] = read
                    installHistory(answers)
                #endif
                case .unauthorizedSource:
                    if !source.isActive { onUnauthorized?(origin) }
                    succeeded = false
                default: succeeded = false
                }
            }
        }
        guard valid() else { return false }
        let related = relatedIDs(source: source, changed: unresolved)
        if !related.isEmpty {
            let query = ItemQuery(ids: Array(related), fields: JellyfinEndpoint.homeRowFields, bypassesResponseCache: true)
            let result = await Deadline.race(deadline) {
                try? await source.libraryService.getItems(userID: source.userID, query: query)
            }
            guard valid() else { return false }
            if let result = result ?? nil {
                changed = patchRelatedCards(result.items.map { $0.stamped(serverID: origin) }) || changed
            } else {
                succeeded = false
            }
        }
        if changed {
            #if !os(tvOS)
            NotificationCenter.default.post(name: .widgetQueueDidChange, object: nil)
            #endif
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
