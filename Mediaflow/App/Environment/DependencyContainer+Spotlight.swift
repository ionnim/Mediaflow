#if !os(tvOS)
import AetherEngine
import CoreSpotlight
import SwiftUI
#if os(iOS)
import BackgroundTasks
import UIKit
#endif

extension DependencyContainer {
    var spotlightProfile: ProfileRef? {
        guard let appState, appState.isAuthenticated, let user = appState.activeUser,
              let serverID = appState.activeServer?.id else { return nil }
        return ProfileRef(serverID: serverID, userID: user.id)
    }

    var canEnableSpotlight: Bool {
        guard !parentalControlsPreferences.hasAnyLockedProfile, let profile = spotlightProfile,
              let user = appState?.activeUser, user.serverID == profile.serverID,
              user.spotlightFolders != nil else { return false }
        return CSSearchableIndex.isIndexingAvailable()
    }

    func setSpotlightEnabled(_ enabled: Bool) {
        guard let profile = spotlightProfile else { return }
        if enabled {
            guard canEnableSpotlight, isActiveProfile(profile), let user = appState?.activeUser else { return }
            spotlight.enable(profile, user: user)
            refreshSpotlight()
        } else {
            spotlight.disable(profile)
            #if os(iOS)
            SpotlightBackground.cancel()
            #endif
        }
    }

    private func spotlightSources(for profile: ProfileRef) -> [SpotlightLibrary.Source] {
        guard !parentalControlsPreferences.hasAnyLockedProfile, spotlightProfile == profile,
              spotlight.grants[profile.id] != nil else { return [] }
        let sources = sharedTitleSources(for: profile).compactMap { source -> SpotlightLibrary.Source? in
            let viewer = source.profile
            guard let grant = spotlight.grants[viewer.id],
                  let session = sessionRegistry.resolve(serverID: viewer.serverID) else { return nil }
            let client = session.isActive ? boundJellyfinClient() : session.client
            let isCurrent = { [weak self] in
                guard let self, !self.parentalControlsPreferences.hasAnyLockedProfile,
                      self.spotlight.grants[profile.id] != nil else { return false }
                return source.isCurrent()
            }
            let cached: (SpotlightPoster) async -> Data? = { [images = jellyfinImageService] endpoint in
                guard isCurrent(), !Task.isCancelled,
                      let url = images.imageURL(itemID: endpoint.itemID, serverID: viewer.serverID, tag: endpoint.tag,
                                                maxWidth: endpoint.portrait ? ImageWidth.avatar : ImageWidth.card)
                else { return nil }
                return await endpoint.cachedThumbnail(for: url)
            }
            let plugin = SpotlightServer(supported: {
                guard let token = client.accessToken else { return false }
                return try await client.mediaflowFeatures(viewerID: viewer.userID, token: token, isCurrent: isCurrent)
                    .contains("spotlight")
            }, page: { query in
                try await client.request(endpoint: query, responseType: SpotlightServer.Page.self, sessionIsCurrent: isCurrent)
            }, pictures: { batch in
                let baseURL = try await client.admittedBaseURL()
                guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
                let (data, _) = try await client.httpClient.requestData(
                    baseURL: baseURL, endpoint: batch,
                    headers: ["Authorization": client.buildAuthHeader(), "Accept": "application/octet-stream"]
                )
                guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
                return data
            }, cached: cached)
            return SpotlightLibrary.Source(profile: viewer, grant: grant, isCurrent: isCurrent, user: {
                try await client.request(endpoint: JellyfinEndpoint.currentUser, responseType: JellyfinUser.self,
                                         sessionIsCurrent: isCurrent)
            }, page: { query in
                try await client.request(endpoint: JellyfinEndpoint.items(userID: viewer.userID, query: query),
                                         responseType: SpotlightCatalog.Page.self, sessionIsCurrent: isCurrent)
            }, directory: {
                guard isCurrent() else { return nil }
                return await session.itemService.peopleDirectory(userID: viewer.userID, serverID: viewer.serverID, refresh: false)
            }, poster: { endpoint in
                let baseURL = try await client.admittedBaseURL()
                guard isCurrent() else { throw CancellationError() }
                try Task.checkCancellation()
                let (data, _) = try await client.httpClient.requestData(
                    baseURL: baseURL, endpoint: endpoint,
                    headers: ["Authorization": client.buildAuthHeader(), "Accept": "image/jpeg"]
                )
                return await SpotlightPoster.thumbnail(data, portrait: endpoint.portrait)
            }, plugin: plugin, serverName: session.server?.name)
        }
        return sources.first?.profile == profile ? sources : []
    }

    private var spotlightIsBusy: Bool {
        guard let appState, !appState.isLoading, appState.pendingDeepLink == nil else { return true }
        if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
            || PerformanceIntervals.shared.hasActiveOperation
            || PlayerModalPresence.isPlayerActive || !ThemeSongPlayer.isQuiet(Self.playerEngine.state)
            || (httpClient as? HTTPClient)?.hasInteractiveWork == true || seerrHTTPClient.hasInteractiveWork
            || downloadStore.items.values.contains(where: { $0.manifest.state == .downloading }) { return true }
        #if os(iOS)
        if !UIApplication.shared.isProtectedDataAvailable || mobileAssistantSearch.searching
            || mobileAssistantPreparation.isWorking || AssistantModelStore.shared.isTransferring { return true }
        #endif
        return false
    }

    @discardableResult
    func refreshSpotlight(_ reason: SpotlightLibrary.Refresh = .ifNeeded) -> Task<Void, Never>? {
        if parentalControlsPreferences.hasAnyLockedProfile {
            spotlight.forgetAll()
            return nil
        }
        guard let profile = spotlightProfile, isActiveProfile(profile) else {
            return spotlight.synchronize([])
        }
        #if os(iOS)
        // A locked phone temporarily hides the protected index. Don't erase a valid
        // catalog on that signal, or mistake it for a change in the user's preference.
        guard UIApplication.shared.isProtectedDataAvailable else { return nil }
        #endif
        guard CSSearchableIndex.isIndexingAvailable() else { return spotlight.synchronize([]) }
        if let user = appState?.activeUser, canEnableSpotlight {
            spotlight.enableByDefault(profile, user: user)
        }
        guard let grant = spotlight.grants[profile.id] else {
            return spotlight.synchronize([])
        }
        if let user = appState?.activeUser, user.policy != nil, user.spotlightFolders != grant.folders {
            spotlight.disable(profile)
            return nil
        }
        spotlight.isBusy = { [weak self] in self?.spotlightIsBusy ?? true }
        return spotlight.synchronize(spotlightSources(for: profile), reason: reason)
    }

    func resolveSpotlight(_ route: SpotlightRoute, for profile: ProfileRef) async throws -> SharedTitleResolver.Match? {
        let sources = spotlightSources(for: profile)
        guard let owner = sources.first, owner.grant.id == route.owner,
              let origin = sources.first(where: { $0.grant.id == route.source }) else { return nil }
        let isCurrent = { [weak self] in
            guard let self else { return false }
            return self.spotlight.isCurrent(owner) && self.spotlight.isCurrent(origin)
        }
        guard isCurrent(), let source = sharedTitleSources(for: profile).first(where: { $0.profile == origin.profile })
        else { return nil }
        let exact = SharedTitleResolver.Source(profile: source.profile, items: source.items, isCurrent: isCurrent)
        do {
            // No provider fallback, no cached detail, no lookup on a different server.
            let match: SharedTitleResolver.Match?
            if route.kind == .person {
                // The server scopes /Items to this viewer. Check policy in parallel
                // with the credit lookup, and only release a result after both succeed.
                let start = ContinuousClock.now
                async let allowed = validateSpotlightAccess(owner, origin)
                let credit = try await SpotlightCatalog.resolveActor(route.itemID, in: exact)
                guard try await allowed, isCurrent(), !Task.isCancelled else { return nil }
                let elapsed = start.duration(to: .now).components
                let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
                LogTap.shared.note("[Spotlight] actorAccessMs=\(ms) matched=\(credit != nil)")
                match = credit
            } else {
                guard try await validateSpotlightAccess(owner, origin), isCurrent() else { return nil }
                guard let item = SharedTitleLink.LibraryItem(itemID: route.itemID, serverID: origin.profile.serverID),
                      let kind = SharedTitleLink.Kind(rawValue: route.kind.rawValue),
                      let link = SharedTitleLink(kind: kind, providers: .init(tmdb: nil, imdb: nil, tvdb: nil),
                                                 libraryItem: item) else { return nil }
                match = try await SharedTitleResolver.resolve(link, sources: [exact])
            }
            if match == nil && isCurrent() { refreshSpotlight(.manual) }
            return match
        } catch SharedTitleResolver.Failure.signInRequired {
            if isCurrent() { spotlight.disable(origin.profile) }
            if origin.profile == profile { throw SharedTitleResolver.Failure.signInRequired }
            return nil
        }
    }

    private func validateSpotlightAccess(_ owner: SpotlightLibrary.Source, _ origin: SpotlightLibrary.Source) async throws -> Bool {
        guard try await spotlight.validate(owner) else { return false }
        if origin.grant.id == owner.grant.id { return true }
        return try await spotlight.validate(origin)
    }
}

/// Keep indexing outside the launch sequence and out of the user's navigation task.
struct SpotlightLifecycle: ViewModifier {
    let dependencies: DependencyContainer
    let appState: AppState
    @Environment(\.scenePhase) private var phase

    private struct Context: Equatable {
        let loading: Bool
        let profile: ProfileRef?
        let policy: JellyfinUser.Policy?
        let protected: Bool
        let sessions: UInt64
        let credentials: UInt64
        let grants: [String: SpotlightLibrary.Grant]
        let active: Bool
    }

    func body(content: Content) -> some View {
        let context = Context(loading: appState.isLoading, profile: dependencies.spotlightProfile,
                              policy: appState.activeUser?.policy,
                              protected: dependencies.parentalControlsPreferences.hasAnyLockedProfile,
                              sessions: dependencies.sessionRegistry.participantsRevision,
                              credentials: dependencies.jellyfinCredentialGeneration,
                              grants: dependencies.spotlight.grants, active: phase == .active)
        content.task(id: context) {
            guard !context.loading || context.protected else { return }
            dependencies.refreshSpotlight(context.active ? .foreground : .ifNeeded)
            #if os(iOS)
            if !context.active {
                if let profile = context.profile, dependencies.spotlight.grants[profile.id] != nil {
                    SpotlightBackground.schedule()
                } else {
                    SpotlightBackground.cancel()
                }
            }
            #endif
            guard context.active, let profile = context.profile, context.grants[profile.id] != nil else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(900)) } catch { return }
                dependencies.refreshSpotlight(.scheduled)
            }
        }
    }
}

#if os(iOS)
/// Keep the fully protected index. A locked background launch defers until data is accessible.
nonisolated enum SpotlightBackground {
    private static let identifier = "\(AppBrand.bundleIdentifier).spotlight"

    static func register(_ dependencies: DependencyContainer) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            nonisolated(unsafe) let task = task
            let work = Task { @MainActor in
                let library = dependencies.spotlight
                defer {
                    task.setTaskCompleted(success: !Task.isCancelled && library.status != .failed && library.status != .cleanupFailed)
                }
                guard !library.grants.isEmpty else { return }
                schedule()
                guard UIApplication.shared.isProtectedDataAvailable,
                      await BackgroundRefreshTask.waitFor({ dependencies.spotlightProfile != nil }),
                      !Task.isCancelled, let profile = dependencies.spotlightProfile,
                      library.grants[profile.id] != nil,
                      let pass = dependencies.refreshSpotlight(.scheduled) else { return }
                await withTaskCancellationHandler {
                    await pass.value
                } onCancel: {
                    Task { @MainActor in
                        // Expiration only limits the system's background window. Never
                        // cancel an active foreground refresh on the user's behalf.
                        if UIApplication.shared.applicationState == .background { pass.cancel() }
                    }
                }
            }
            task.expirationHandler = { work.cancel() }
        }
    }

    static func schedule() {
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    static func cancel() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
    }
}
#endif
#endif
