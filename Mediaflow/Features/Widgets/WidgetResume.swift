import Foundation

/// A poster is specific. A command and the Quick Access button always follow
/// the first playable item of the current Home row, regardless of widget paging.
enum ResumeTarget {
    case latest
    #if !os(tvOS)
    case poster(String, reference: (JellyfinItem) -> String)
    #endif

    func select(in items: [JellyfinItem]) -> JellyfinItem? {
        switch self {
        case .latest: items.first
        #if !os(tvOS)
        case .poster(let id, let reference): items.first { reference($0) == id }
        #endif
        }
    }
}

extension DeepLinkRequest {
    /// Resolve only the request bound by AppState after session restoration.
    func resumePlayback(app: AppState, dependencies: DependencyContainer, revision: UInt64) async throws -> HomeResumeLaunch? {
        guard app.pendingSharedTitle?.id == id,
              let identity = StatisticsIdentity(appState: app, dependencies: dependencies),
              identity.profile == profile else { return nil }
        switch destination {
        case .continueWatching:
            let source = ResumeSource(profile: identity.profile, dependencies: dependencies, app: app, revision: revision,
                                      authorized: { identity.isCurrent(appState: app, dependencies: dependencies) })
            return try await source.launch(target: .latest)
        #if !os(tvOS)
        case .widget(let link):
            guard let owner = link.owner else { return nil }
            let session = WidgetSession(identity: identity, dependencies: dependencies, app: app,
                                        owner: owner, revision: revision)
            guard let target = link.playbackTarget(referenceFor: session.reference(for:)) else { return nil }
            return try await session.resumeSource.launch(target: target)
        #endif
        default: return nil
        }
    }
}

extension HomeViewModel {
    /// Ask for the same row even if its display on Home was switched off.
    func resumeQueue() async throws -> [JellyfinItem] {
        let config = HomeRowConfig(type: .continueWatching, isEnabled: true, sortOrder: 0)
        let result = await fetch(RowFetch(config: config, isTag: false, type: config.type, id: config.id))
        try Task.checkCancellation()
        switch result {
        case .playback(let rows): return mergedPlaybackRow(rows, type: .continueWatching).items
        case .emptied: return []
        default: throw StatisticsServiceError.sourceUnavailable
        }
    }
}

/// A command uses the authenticated scene. A widget also needs a live owner
/// binding, including when a snapshot is built without a scene.
struct ResumeSource {
    enum Failure: Error { case empty }

    let profile: ProfileRef
    let dependencies: DependencyContainer
    let app: AppState
    let revision: UInt64
    let authorized: () -> Bool

    var isCurrent: Bool {
        authorized()
            && dependencies.sessionRegistry.participantsRevision == revision
            && !dependencies.parentalControlsPreferences.hasAnyLockedProfile
            && dependencies.parentalGate.activeRequest == nil
    }

    var statistics: JellyfinStatisticsService {
        JellyfinStatisticsService(client: dependencies.jellyfinClient, profile: profile,
                                  isCurrent: { isCurrent })
    }

    func viewer() async throws -> JellyfinUser {
        let viewer = try await statistics.viewer()
        guard let policy = viewer.policy, policy.isDisabled != true,
              policy.accessSchedules?.isEmpty != false else { throw StatisticsServiceError.accessDenied }
        return viewer
    }

    func queue() async throws -> [JellyfinItem] {
        guard isCurrent else { throw CancellationError() }
        let home = HomeViewModel(libraryService: dependencies.jellyfinLibraryService,
                                 imageService: dependencies.jellyfinImageService,
                                 userID: profile.userID, serverID: profile.serverID,
                                 sources: dependencies.homeSources(activeUserID: profile.userID))
        let items = try await home.resumeQueue()
        guard isCurrent else { throw CancellationError() }
        return items.filter { HomeResumeLaunch.canStart($0) }
    }

    func launch(target: ResumeTarget) async throws -> HomeResumeLaunch? {
        let dismissal = app.requestPlayerDismissal
        guard !Task.isCancelled, isCurrent,
              try await viewer().policy?.enableMediaPlayback != false else { return nil }
        // Never start from a cursor, cached ticks, or an item ID supplied by a URL.
        let items = try await queue()
        if case .latest = target, items.isEmpty { throw Failure.empty }
        guard let item = target.select(in: items),
              let origin = item.serverID, let session = dependencies.sessionRegistry.resolve(serverID: origin),
              session.server?.id == origin else { return nil }
        let user = session.userID
        if !session.isActive {
            let viewer = try await JellyfinAuthService(client: session.client).getCurrentUser()
            guard viewer.id == user, viewer.serverID == origin, let policy = viewer.policy,
                  policy.isDisabled != true, policy.enableMediaPlayback != false,
                  policy.accessSchedules?.isEmpty != false, isCurrent else { return nil }
        }
        let current = try await session.itemService.getItemDetail(userID: user, itemID: item.id)
        guard !Task.isCancelled, isCurrent, dismissal == app.requestPlayerDismissal,
              current.id == item.id, current.type == item.type, current.serverID == nil || current.serverID == origin,
              dependencies.sessionRegistry.resolve(serverID: origin) === session, session.userID == user else { return nil }
        return HomeResumeLaunch(current.stamped(serverID: origin), fromBeginning: false,
                                appState: app, dependencies: dependencies, authorized: { isCurrent })
    }
}

#if !os(tvOS)
import CryptoKit

extension ShelfSnapshot {
    static func reference(_ key: String, owner: UUID) -> String {
        SHA256.hash(data: Data((owner.uuidString + "|" + key).utf8)).prefix(16)
            .map { String(format: "%02x", $0) }.joined()
    }
}

extension ShelfLink {
    var startsPlayback: Bool { action == .play || action == .latest }

    func playbackTarget(referenceFor: @escaping (JellyfinItem) -> String) -> ResumeTarget? {
        switch action {
        case .latest: .latest
        case .play: reference.map { .poster($0, reference: referenceFor) }
        default: nil
        }
    }
}

struct WidgetSession {
    let identity: StatisticsIdentity
    let dependencies: DependencyContainer
    let app: AppState
    let owner: UUID
    let revision: UInt64
    var widgetAccess: WidgetAccess = .shared
    var background: (@MainActor () -> Bool)?

    /// A scheduled launch may have no scene. Never mark the UI authenticated
    /// just to check the persisted profile, and stop if a scene takes over.
    var isHeadless: Bool {
        background != nil && app.isLoading && !app.isAuthenticated && app.profileKey == nil
    }

    private var currentIdentity: Bool {
        if let background, !background() { return false }
        if isHeadless {
            return dependencies.matchesReadProfile(profile, headless: true)
                && identity == StatisticsIdentity(profile: identity.profile, appState: app, dependencies: dependencies)
        }
        return identity.isCurrent(appState: app, dependencies: dependencies)
    }

    var profile: ProfileKey { ProfileKey(serverID: identity.profile.serverID, userID: identity.profile.userID) }
    var resumeSource: ResumeSource {
        ResumeSource(profile: identity.profile, dependencies: dependencies, app: app, revision: revision,
                     authorized: { currentIdentity && widgetAccess.matches(profile, owner: owner) })
    }

    var isCurrent: Bool { resumeSource.isCurrent }
    var statistics: JellyfinStatisticsService { resumeSource.statistics }
    func viewer() async throws -> JellyfinUser { try await resumeSource.viewer() }

    func reference(for item: JellyfinItem) -> String {
        let user = dependencies.sessionRegistry.resolve(serverID: item.serverID)?.userID ?? profile.userID
        return ShelfSnapshot.reference(user + "|" + item.originKey, owner: owner)
    }

    func resume(_ items: [JellyfinItem]) -> WidgetContent {
        let images = dependencies.jellyfinImageService
        var output = WidgetContent(value: ShelfSnapshot(owner: owner, kind: .resume))
        for item in items {
            let progress = ResumeIndicator.fraction(playedPercentage: item.userData?.playedPercentage,
                                                    playbackPositionTicks: item.userData?.playbackPositionTicks)
            var subtitle: [String] = []
            if item.type == .episode, let season = item.parentIndexNumber, let number = item.indexNumber {
                subtitle.append("С\(season) Э\(number)")
            }
            if let ticks = item.resumeRemainingTicks {
                subtitle.append("Ещё \(ticks / 600_000_000) мин")
            }
            let card = ShelfSnapshot.Card(id: reference(for: item), title: String((item.seriesName ?? item.name).prefix(120)),
                                          detail: subtitle.isEmpty ? nil : subtitle.joined(separator: " · "), progress: progress)
            // Use series art even for an unplayed Next Up episode to avoid revealing the still.
            let url = item.type == .episode ? images.seriesArtworkURL(for: item, maxWidth: 768)
                : images.backdropURL(for: item, maxWidth: 768) ?? images.posterURL(for: item, maxWidth: 512)
            output.append(card, image: url)
        }
        return output
    }
}

/// URLs and authentication stay in the app. ImageFetch uses the same server and redirect
/// policy as cards in the app. Re-encoding removes EXIF and bounds the group payload.
struct WidgetContent {
    var value: ShelfSnapshot
    private(set) var images: [URL: [Int]] = [:]

    mutating func append(_ card: ShelfSnapshot.Card, image: URL?) {
        var card = card
        if let image {
            // The same series art can appear on multiple release days.
            images[image, default: []].append(value.cards.count)
            card.artworkKey = artworkKey(for: image)
        }
        value.cards.append(card)
    }

    private func artworkKey(for url: URL) -> String? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.user = nil
        parts.password = nil
        parts.fragment = nil
        // Only image parameters participate. A token refresh should not invalidate the poster.
        parts.queryItems = parts.queryItems?.filter {
            ["tag", "maxwidth", "maxheight", "quality"].contains($0.name.lowercased())
        }
        guard let source = parts.string else { return nil }
        return ShelfSnapshot.reference("artwork-v1|" + source, owner: value.owner)
    }

    mutating func reuseArtwork(from prior: ShelfSnapshot) {
        guard prior.owner == value.owner, prior.kind == value.kind, prior.status == .ready,
              prior.valid(at: value.date).status == .ready else { return }
        let previous = Dictionary(prior.cards.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (url, indices) in images {
            guard let index = indices.first(where: { index in
                let card = value.cards[index]
                guard let key = card.artworkKey, let old = previous[card.id], old.artworkKey == key,
                      old.artwork != nil, let date = old.artworkDate else { return false }
                // A saved snapshot may stay visible for days. Still refresh an unversioned
                // image after a day when we have a new, verified response from the server.
                return date <= value.date && value.date.timeIntervalSince(date) < 24 * 3600
            }), let cached = previous[value.cards[index].id] else { continue }
            for index in indices {
                value.cards[index].artwork = cached.artwork
                value.cards[index].artworkDate = cached.artworkDate
            }
            images.removeValue(forKey: url)
        }
    }

    func illustrated(auth: ImageAuth) async -> ShelfSnapshot {
        var result = value
        let poster = value.kind == .watchlist
        let jobs = images.sorted { ($0.value.first ?? 0) < ($1.value.first ?? 0) }
        await withTaskGroup(of: ([Int], Data?).self) { group in
            var iterator = jobs.makeIterator()
            func addNext() {
                guard !Task.isCancelled, let (url, indices) = iterator.next() else { return }
                group.addTask {
                    let request = ImageCache.request(for: url, auth: auth, timeout: 4)
                    guard !Task.isCancelled, case .whole(let data) = await ImageFetch.load(request),
                          !Task.isCancelled else { return (indices, nil) }
                    return (indices, await ArtworkThumbnail.widget(data, poster: poster))
                }
            }
            for _ in 0..<3 { addNext() }
            for await (indices, data) in group {
                if let data, !Task.isCancelled {
                    for index in indices {
                        result.cards[index].artwork = data
                        result.cards[index].artworkDate = value.date
                    }
                }
                addNext()
            }
        }
        return result
    }
}
#endif
