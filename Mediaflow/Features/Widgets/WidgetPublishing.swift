#if !os(tvOS)
import SwiftUI
import WidgetKit
#if os(macOS)
import AppKit
#endif

/// The profile binding is private to the app. Keeping it across a normal process exit lets
/// AppRouter validate cold launches. A sign-out (even followed by the same login) rotates it.
@MainActor
struct WidgetAccess {
    static let shared = WidgetAccess(defaults: .standard, storage: { ShelfStore.shared }) { kind in
        if let kind { WidgetCenter.shared.reloadTimelines(ofKind: kind.identifier) }
        else { WidgetCenter.shared.reloadAllTimelines() }
    }

    let defaults: UserDefaults
    let storage: () -> ShelfStore?
    let reload: (ShelfKind?) -> Void

    private let binding = "widget.owner.v1"
    private let identity = "widget.profile.v1"
    private let policy = "widget.policy.v1"
    private let catalog = "widget.catalog.v1"
    private let interval = "widget.interval.v1"

    var hasBinding: Bool { defaults.string(forKey: binding) != nil }

    /// Only a timing hint in app-private preferences. Recheck WidgetCenter
    /// on every wake before deciding what data to fetch.
    var refreshInterval: TimeInterval? {
        guard hasBinding else { return nil }
        let saved = defaults.double(forKey: interval)
        return saved > 0 ? saved : 15 * 60
    }

    func keepOnly(_ kinds: Set<ShelfKind>, owner: UUID) {
        guard let store = storage(), store.owner == owner else { return }
        let delay = kinds.contains(.streams) ? ShelfKind.streams.staleAfter
            : kinds.contains(.requests) ? 15 * 60 : ShelfKind.libraries.staleAfter
        defaults.set(delay, forKey: interval)
        store.keepOnly(kinds, for: owner)
    }

    static func installed() async -> Set<ShelfKind>? {
        guard let configurations = try? await WidgetCenter.shared.currentConfigurations() else { return nil }
        return Set(ShelfKind.allCases.filter { kind in
            configurations.contains { $0.kind == kind.identifier }
        })
    }

    func matches(_ profile: ProfileKey, owner: UUID) -> Bool {
        defaults.string(forKey: binding) == owner.uuidString
            && defaults.string(forKey: identity) == profile.storageScope
            && storage()?.owner == owner
    }

    func activate(_ profile: ProfileKey) -> UUID? {
        guard let store = storage() else { return nil }
        if let id = store.owner, matches(profile, owner: id) { return id }
        clear()
        let id = UUID()
        do { try store.activate(id) } catch { return nil }
        defaults.set(profile.storageScope, forKey: identity)
        defaults.set(id.uuidString, forKey: binding)
        return id
    }

    func clear() {
        let saved = hasBinding
        for key in [binding, identity, policy, catalog, interval] { defaults.removeObject(forKey: key) }
        guard saved else { return }
        storage()?.revoke()
        reload(nil)
    }

    /// A process with no scene has no in-memory policy to compare with. Invalidate
    /// previous snapshots before fetching under different rights, even on timeout.
    func checkPolicy(_ value: JellyfinUser.Policy, owner: UUID) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(value) else { return false }
        let current = ShelfSnapshot.reference(String(decoding: data, as: UTF8.self), owner: owner)
        let previous = defaults.string(forKey: policy)
        guard previous != current else { return true }
        defaults.set(current, forKey: policy)
        if previous != nil {
            storage()?.keepOnly([], for: owner)
            reload(nil)
        }
        return previous == nil
    }

    func checkCatalog(_ user: SeerrUser, server: String, owner: UUID) {
        let current = ShelfSnapshot.reference("\(server)|\(user.id)|\(user.permissions ?? 0)", owner: owner)
        if let previous = defaults.string(forKey: catalog), previous != current {
            invalidateCatalog(owner: owner)
        }
        defaults.set(current, forKey: catalog)
    }

    var hadCatalog: Bool { defaults.string(forKey: catalog) != nil }

    func invalidateCatalog(owner: UUID) {
        defaults.removeObject(forKey: catalog)
        for kind in [ShelfKind.requests, .premieres, .watchlist] where storage()?.read(kind)?.hasSnapshot == true {
            publish(.init(owner: owner, kind: kind, status: .restricted))
        }
    }

    @discardableResult
    func publish(_ value: ShelfSnapshot) -> Bool {
        guard let store = storage() else { return false }
        do { try store.write(value) } catch { return false }
        for kind in ShelfKind.allCases where kind.source == value.kind { reload(kind) }
        return true
    }
}

/// A system wake may only refresh an existing grant. It cannot pick a server,
/// choose another remembered user, or turn a signed-out UI into a signed-in one.
struct BackgroundWidgets {
    let session: WidgetSession
    let installed: Set<ShelfKind>
    let affected: Set<ShelfKind>

    static func prepare(
        _ dependencies: DependencyContainer, access: WidgetAccess = .shared,
        configurations: @MainActor () async -> Set<ShelfKind>? = WidgetAccess.installed,
        whileBackground: @escaping @MainActor () -> Bool
    ) async -> Self? {
        guard access.hasBinding, whileBackground(), !Task.isCancelled,
              let store = access.storage(), let owner = store.owner,
              let app = dependencies.appState, let ref = dependencies.activeProfileRef() else { return nil }
        let profile = ProfileKey(serverID: ref.serverID, userID: ref.userID)
        guard access.matches(profile, owner: owner),
              !dependencies.parentalControlsPreferences.hasAnyLockedProfile,
              dependencies.parentalGate.activeRequest == nil else {
            access.clear()
            return nil
        }
        let headless = app.isLoading && !app.isAuthenticated && app.profileKey == nil
        guard headless || (app.isAuthenticated && app.profileKey == profile && !app.isLoading),
              let kinds = await configurations(), !Task.isCancelled, whileBackground(),
              dependencies.isActiveProfile(ref), access.matches(profile, owner: owner) else { return nil }
        guard !kinds.isEmpty else { access.clear(); return nil }
        // Only a scene-less launch may need to reload the active token from Keychain.
        if headless, dependencies.jellyfinClient.accessToken == nil {
            guard app.isLoading, !app.isAuthenticated, dependencies.restoreSession() else { return nil }
        }
        let identity = StatisticsIdentity(profile: ref, appState: app, dependencies: dependencies)
        let session = WidgetSession(identity: identity, dependencies: dependencies, app: app, owner: owner,
                                    revision: dependencies.sessionRegistry.participantsRevision, widgetAccess: access,
                                    background: { whileBackground() && (headless ? !app.isAuthenticated : app.isAuthenticated) })
        guard session.isCurrent else { return nil }
        access.keepOnly(kinds, owner: owner)
        let now = Date.now
        let affected = kinds.filter { kind in
            if kind == .streams || kind == .requests { return true }
            guard let prior = store.read(kind, at: now), prior.hasSnapshot else { return true }
            return prior.stale <= now
        }
        guard !affected.isEmpty else { return nil }
        return Self(session: session, installed: kinds, affected: affected)
    }

    var needsCatalog: Bool { !installed.isDisjoint(with: [.requests, .premieres, .watchlist]) }

    func refresh(afterSeerr: Task<Void, Never>? = nil) async {
        guard session.isCurrent, !Task.isCancelled else { return }
        await session.update(affected, installed: installed, afterSeerr: afterSeerr)
    }
}

#if os(macOS)
/// The app can remain running with all windows hidden. No login item or
/// independent network client in the extension is needed.
enum MacWidgetRefresh {
    private static let activity = NSBackgroundActivityScheduler(identifier: AppBrand.bundleIdentifier + ".widgets")

    static func register(_ dependencies: DependencyContainer) {
        guard ShelfStore.shared != nil else { return }
        activity.interval = 15 * 60
        activity.repeats = true
        activity.schedule { completion in
            Task { @MainActor in
                defer { completion(.finished) }
                guard dependencies.appState?.isAuthenticated == true else { return }
                let widgets = await BackgroundWidgets.prepare(dependencies) {
                    !NSApplication.shared.isActive && !activity.shouldDefer
                }
                await widgets?.refresh()
            }
        }
    }
}
#endif

/// Compare with the last *finished* update. A cancelled request must not consume
/// changes from one source when another source invalidates the task.
struct WidgetChanges: Equatable {
    var playback = 0
    var requests = 0
    var watchlist = 0

    func affected(since previous: Self?, installed: Set<ShelfKind>) -> Set<ShelfKind> {
        guard let previous else { return installed }
        var result: Set<ShelfKind> = []
        if playback != previous.playback { result.formUnion([.resume, .shortcuts, .streams]) }
        if requests != previous.requests { result.insert(.requests) }
        if watchlist != previous.watchlist { result.insert(.watchlist) }
        return result.intersection(installed)
    }
}

struct WidgetPublishing: ViewModifier {
    let app: AppState
    let dependencies: DependencyContainer
    let locked: Bool
    @Environment(\.scenePhase) private var phase
    @State private var playbackRevision = 0
    @State private var requestRevision = 0
    @State private var completed: Completed?

    private struct Access: Equatable {
        let identity: StatisticsIdentity?
        let loading: Bool
        let locked: Bool
        let policy: JellyfinUser.Policy?
        let revision: UInt64
        let seerr: Int?
        let seerrServer: String?
        let permissions: Int?
        let hidden: Bool
        let spoilers: SpoilerPolicy?
    }

    private struct Refresh: Equatable {
        let access: Access
        let active: Bool
        let network: Int
        let restoringCatalog: Bool
        let changes: WidgetChanges
    }

    private struct Completed {
        let request: Refresh
        let owner: UUID
        let installed: Set<ShelfKind>
        var nextStreams: ContinuousClock.Instant

        func baseline(for new: Refresh, owner: UUID, installed: Set<ShelfKind>) -> WidgetChanges? {
            guard self.owner == owner, self.installed == installed, request.access == new.access,
                  request.network == new.network, request.restoringCatalog == new.restoringCatalog else { return nil }
            return request.changes
        }
    }

    func body(content: Content) -> some View {
        let spoilers = dependencies.spoilerPolicy(userID: app.profileKey?.userID)
        let access = Access(identity: StatisticsIdentity(appState: app, dependencies: dependencies),
                            loading: app.isLoading, locked: locked || dependencies.parentalControlsPreferences.hasAnyLockedProfile,
                            policy: app.activeUser?.policy, revision: dependencies.sessionRegistry.participantsRevision,
                            seerr: app.activeSeerrUser?.id, seerrServer: app.activeSeerrServer?.id,
                            permissions: app.activeSeerrUser?.permissions, hidden: dependencies.appearancePreferences.isTabHidden(.catalog),
                            spoilers: spoilers.hideEpisodeTitles ? spoilers : nil)
        let changes = WidgetChanges(playback: playbackRevision, requests: requestRevision,
                                    watchlist: dependencies.watchlistStore.revision)
        let request = Refresh(access: access, active: phase == .active, network: app.requestContentReload,
                              restoringCatalog: dependencies.isRestoringSeerrForActiveProfile, changes: changes)
        content
            .onChange(of: access, initial: true) { previous, current in
                if current.locked || (!current.loading && current.identity == nil)
                    || (previous.policy != nil && previous.policy != current.policy)
                    || (!previous.loading && previous.identity != nil && previous.revision != current.revision)
                    || (previous.seerr != nil && (previous.seerr != current.seerr || previous.seerrServer != current.seerrServer
                        || previous.permissions != current.permissions)) || (!previous.hidden && current.hidden) {
                    WidgetAccess.shared.clear()
                } else if previous.spoilers != current.spoilers, current.spoilers != nil,
                          let profile = app.profileKey, let owner = ShelfStore.shared?.owner,
                          WidgetAccess.shared.matches(profile, owner: owner),
                          ShelfStore.shared?.read(.premieres)?.cards.contains(where: { $0.detail != nil }) == true {
                    // Hide old episode lines immediately without resetting other shelves or cursors.
                    WidgetAccess.shared.publish(.init(owner: owner, kind: .premieres, status: .expired))
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .playbackProgressDidChange)) { _ in playbackRevision &+= 1 }
            .onReceive(NotificationCenter.default.publisher(for: .seerrRequestsDidChange)) { _ in requestRevision &+= 1 }
            .onReceive(NotificationCenter.default.publisher(for: .widgetQueueDidChange)) { _ in playbackRevision &+= 1 }
            .onDisappear { completed = nil }
            .task(id: request) {
                guard request.active, !access.loading, !access.locked, let identity = access.identity,
                      let profile = app.profileKey, identity.isCurrent(appState: app, dependencies: dependencies) else {
                    completed = nil
                    return
                }
                guard let kinds = await WidgetAccess.installed(), !Task.isCancelled else { return }
                guard !kinds.isEmpty else { WidgetAccess.shared.clear(); return }
                guard identity.isCurrent(appState: app, dependencies: dependencies),
                      let owner = WidgetAccess.shared.activate(profile) else { return }
                let baseline = completed?.baseline(for: request, owner: owner, installed: kinds)
                let affected = changes.affected(since: baseline, installed: kinds)
                if baseline == nil { WidgetAccess.shared.keepOnly(kinds, owner: owner) }
                let session = WidgetSession(identity: identity, dependencies: dependencies, app: app,
                                            owner: owner, revision: access.revision)
                if !affected.isEmpty {
                    await session.update(affected, installed: kinds)
                    guard !Task.isCancelled, session.isCurrent else { return }
                }
                // A watchlist edit must not postpone the periodic stream check.
                var next: ContinuousClock.Instant = affected.contains(.streams)
                    ? .now + .seconds(90) : completed?.nextStreams ?? .now
                completed = Completed(request: request, owner: owner, installed: kinds, nextStreams: next)
                while kinds.contains(.streams), app.activeUser?.policy?.isAdministrator == true, session.isCurrent {
                    do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
                    guard session.isCurrent else { return }
                    await session.update([.streams], installed: kinds)
                    guard !Task.isCancelled, session.isCurrent else { return }
                    next = .now + .seconds(90)
                    completed?.nextStreams = next
                }
            }
    }
}

extension Notification.Name {
    static let widgetQueueDidChange = Notification.Name("Mediaflow.widgetQueueDidChange")
}

/// Only an identified transport failure can reuse a previous result. In particular
/// an empty response, a removed title and a denied request must replace it.
enum WidgetRefreshFailure {
    case temporary, denied, unavailable

    init(_ error: Error) {
        switch error {
        case APIError.unauthorized, APIError.httpError(401, _), APIError.httpError(403, _),
             StatisticsServiceError.accessDenied, StatisticsServiceError.libraryAccessDenied:
            self = .denied
        case APIError.timeout, APIError.serverUnreachable, APIError.httpError(408, _),
             APIError.httpError(429, _), APIError.httpError(500...599, _):
            self = .temporary
        case APIError.networkError(let cause):
            self = Self(cause)
        case let error as URLError where [.networkConnectionLost, .timedOut, .notConnectedToInternet,
                                         .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(error.code):
            self = .temporary
        default:
            self = .unavailable
        }
    }

    func snapshot(for kind: ShelfKind, owner: UUID, store: ShelfStore?, at now: Date = .now) -> ShelfSnapshot {
        if self == .temporary, var previous = store?.read(kind, at: now),
           previous.owner == owner, previous.hasSnapshot {
            previous.refreshFailed = true
            return previous
        }
        return ShelfSnapshot(owner: owner, kind: kind.source, date: now,
                             status: self == .denied ? .restricted : .unavailable)
    }
}

extension WidgetSession {
    func update(_ affected: Set<ShelfKind>, installed: Set<ShelfKind>,
                afterSeerr: Task<Void, Never>? = nil) async {
        let user: JellyfinUser
        do {
            user = try await viewer()
        } catch {
            guard isCurrent, !Task.isCancelled else { return }
            if WidgetRefreshFailure(error) == .denied {
                widgetAccess.clear()
            } else {
                failed(error, for: affected)
            }
            return
        }
        guard isCurrent, !Task.isCancelled else { return }
        // A server-side policy change takes precedence over a scoped content update.
        guard let policy = user.policy else { return }
        let samePolicy = widgetAccess.checkPolicy(policy, owner: owner)
            && (isHeadless || policy == app.activeUser?.policy)
        let kinds = samePolicy ? affected : installed
        // Independent services. An unreachable Seerr must not suppress a Jellyfin update.
        async let stats: Void = updateStatistics(kinds, user: user, samePolicy: samePolicy)
        async let catalog: Void = updateCatalog(kinds, installed: installed, samePolicy: samePolicy, afterSeerr: afterSeerr)
        async let playback: Void = updatePlayback(kinds, user: user, samePolicy: samePolicy)
        _ = await (playback, catalog, stats)
    }

    private func updatePlayback(_ kinds: Set<ShelfKind>, user: JellyfinUser, samePolicy: Bool) async {
        guard kinds.contains(.resume) || kinds.contains(.shortcuts) else { return }
        guard user.policy?.enableMediaPlayback != false else {
            publish(.init(owner: owner, kind: .resume, status: .restricted))
            return
        }
        do {
            let items = try await resumeSource.queue()
            if kinds.contains(.resume) { await publish(resume(items)) }
            else { publish(.init(owner: owner, kind: .resume, resumeAvailable: !items.isEmpty)) }
        } catch { failed(error, for: [.resume], samePolicy: samePolicy) }
    }

    private func updateStatistics(_ kinds: Set<ShelfKind>, user: JellyfinUser, samePolicy: Bool) async {
        if kinds.contains(.streams) {
            do { publish(try await streams(user)) }
            catch { failed(error, for: [.streams], samePolicy: samePolicy) }
        }
        let needed = kinds.intersection([.libraries, .storage])
        guard !needed.isEmpty else { return }
        do { try await libraries(needed, viewer: user) }
        catch { failed(error, for: needed, samePolicy: samePolicy) }
    }

    private func updateCatalog(_ kinds: Set<ShelfKind>, installed: Set<ShelfKind>, samePolicy: Bool,
                               afterSeerr: Task<Void, Never>?) async {
        let needed = kinds.intersection([.requests, .premieres])
        var refreshWatchlist = kinds.contains(.watchlist)
        guard !needed.isEmpty || refreshWatchlist else { return }
        await afterSeerr?.value
        guard isCurrent, !Task.isCancelled else { return }
        if background != nil, !app.isSeerrConnected, dependencies.seerrClient.serverID != nil {
            // A transient failure during cold restore leaves the scoped cookie intact.
            failed(APIError.serverUnreachable, for: needed, samePolicy: samePolicy)
            return
        }
        // A cold launch restores Seerr asynchronously. Completion changes Refresh
        // and runs this again. Do not publish "disabled" while it is still restoring.
        if samePolicy && !hasCatalog && dependencies.isRestoringSeerrForActiveProfile { return }
        var source: WidgetCatalog?
        do {
            source = try await catalog()
            if let source, let server = app.activeSeerrServer?.id {
                widgetAccess.checkCatalog(source.user, server: server, owner: owner)
            } else {
                if background != nil, widgetAccess.hadCatalog { widgetAccess.invalidateCatalog(owner: owner) }
                for kind in needed { publish(.init(owner: owner, kind: kind, status: .disabled)) }
            }
        } catch {
            // A failed permission check applies to all installed Seerr surfaces, even
            // when only the requests list triggered the check. Local saves are reverified below.
            let failure = WidgetRefreshFailure(error)
            if failure == .denied {
                if isCurrent, !Task.isCancelled { widgetAccess.invalidateCatalog(owner: owner) }
                refreshWatchlist = installed.contains(.watchlist)
                failed(error, for: installed.intersection([.requests, .premieres, .watchlist]))
            } else {
                failed(error, for: needed, samePolicy: samePolicy)
                if failure == .temporary, samePolicy, refreshWatchlist,
                   widgetAccess.storage()?.read(.watchlist)?.hasSnapshot == true {
                    // A missing Seerr response would otherwise drop all catalog-only
                    // saves from a mixed list. Still honor local removals below.
                    failed(error, for: [.watchlist])
                    refreshWatchlist = false
                }
            }
        }
        if kinds.contains(.requests), let source, source.isCurrent, !Task.isCancelled {
            do { publish(try await source.requestSnapshot()) }
            catch { failed(error, for: [.requests], samePolicy: samePolicy) }
        }
        if refreshWatchlist, isCurrent, !Task.isCancelled {
            do { await publish(try await watchlist(catalog: source)) }
            catch { failed(error, for: [.watchlist], samePolicy: samePolicy) }
        }
        if kinds.contains(.premieres), let source, source.isCurrent, !Task.isCancelled {
            do { await publish(try await source.premieres()) }
            catch { failed(error, for: [.premieres], samePolicy: samePolicy) }
        }
    }

    private func failed(_ error: Error, for kinds: Set<ShelfKind>, samePolicy: Bool = true) {
        guard isCurrent, !Task.isCancelled, !(error is CancellationError) else { return }
        let failure = WidgetRefreshFailure(error)
        let store = samePolicy ? widgetAccess.storage() : nil
        for kind in Set(kinds.map(\.source)) {
            var value = failure.snapshot(for: kind, owner: owner, store: store)
            if kind == .watchlist, value.hasSnapshot {
                // Removing a saved title locally takes effect even while offline.
                let state = try? dependencies.watchlistStore.state(for: profile)
                let saved = Set(state?.changes.compactMap { change -> String? in
                    guard let title = change.title else { return nil }
                    if let library = title.library {
                        guard dependencies.watchlistSession(for: library) != nil else { return nil }
                    } else if !hasCatalog { return nil }
                    return ShelfSnapshot.reference(change.id.uuidString, owner: owner)
                } ?? [])
                value.cards.removeAll { !saved.contains($0.id) }
                if value.cards.isEmpty, state?.hasSavedTitles != false { value.status = .unavailable }
            }
            publish(value)
        }
    }

    func publish(_ value: ShelfSnapshot) {
        guard isCurrent, !Task.isCancelled else { return }
        let written = widgetAccess.publish(value)
        if background != nil {
            let state = value.refreshFailed == true ? "stale" : value.status.rawValue
            LogTap.shared.note("[Widgets] Background \(value.kind.rawValue) \(written ? state : "write failed")")
        }
    }

    func publish(_ content: WidgetContent) async {
        guard isCurrent, !Task.isCancelled else { return }
        var content = content
        // Keep verified cards illustrated if the app moves to the background mid-download.
        if let prior = widgetAccess.storage()?.read(content.value.kind) {
            content.reuseArtwork(from: prior)
        }
        publish(content.value)
        guard !content.images.isEmpty else { return }
        let value = await content.illustrated(auth: .snapshot(dependencies.sessionRegistry))
        if value != content.value { publish(value) }
    }
}
#endif
