#if !os(tvOS)
import Foundation

extension WidgetSession {
    var hasCatalog: Bool {
        let visible = isHeadless
            ? !dependencies.profileSettings.settings(for: profile).appearance.isTabHidden(.catalog)
            : dependencies.canOpenWatchlistCatalog(for: profile)
        return visible && dependencies.myRequestsSeerrUserID != nil
            && app.activeSeerrServer?.id == dependencies.seerrClient.serverID
    }

    /// Keep a Seerr response bound to both identities even when only the cookie changes.
    func catalog() async throws -> WidgetCatalog? {
        guard isCurrent, hasCatalog, let user = app.activeSeerrUser else { return nil }
        let source = WidgetCatalog(session: self, user: user, generation: dependencies.seerrClient.sessionGeneration)
        try await source.check()
        return source
    }

    static var watchlistQuery: ItemQuery {
        ItemQuery(includeItemTypes: [.movie, .series], enableTotalRecordCount: false,
                  enableUserData: false, enableImages: true, enableImageTypes: [.primary],
                  fields: "ProviderIds,ImageTags")
    }

    func watchlist(catalog: WidgetCatalog?) async throws -> WidgetContent {
        let saved = try dependencies.watchlistStore.state(for: profile)
        var output = WidgetContent(value: .init(owner: owner, kind: .watchlist))
        let entries = Array(saved.changes.lazy.filter { $0.title != nil }.prefix(16))
        let matches = await dependencies.savedLibraryMatches(entries, for: profile, query: Self.watchlistQuery,
                                                             headless: isHeadless)
        for change in entries {
            guard isCurrent, !Task.isCancelled else { throw CancellationError() }
            guard let title = change.title else { continue }
            let image: URL?
            if let library = title.library {
                guard let match = matches[change.id], match.profile == library.profile,
                      dependencies.watchlistSession(for: library) != nil else { continue }
                let item = match.item.stamped(serverID: match.profile.serverID)
                image = dependencies.jellyfinImageService.posterURL(for: item, maxWidth: 384)
            } else if catalog?.isCurrent == true, title.catalogMedia != nil {
                image = dependencies.seerrImageURLs.poster(path: title.catalogPosterPath, size: .w342)
            } else { continue }
            let id = ShelfSnapshot.reference(change.id.uuidString, owner: owner)
            output.append(.init(id: id, title: String(title.name.prefix(120))), image: image)
            if output.value.cards.count == 8 { break }
        }
        if output.value.cards.isEmpty, saved.hasSavedTitles {
            output.value.status = .unavailable
        }
        return output
    }
}

struct WidgetCatalog {
    let session: WidgetSession
    let user: SeerrUser
    let generation: UInt64
    var dependencies: DependencyContainer { session.dependencies }
    var owner: UUID { session.owner }
    var access: CatalogViewModel.RequestAccess { .init(user) }
    var isCurrent: Bool {
        session.isCurrent && session.hasCatalog && dependencies.seerrClient.sessionGeneration == generation
            && dependencies.myRequestsSeerrUserID == user.id && access == .init(session.app.activeSeerrUser)
    }

    func check() async throws {
        guard isCurrent, !Task.isCancelled else { throw CancellationError() }
        let fresh = try await dependencies.seerrAuthService.currentUser()
        guard isCurrent, !Task.isCancelled else { throw CancellationError() }
        guard fresh.id == user.id, access == .init(fresh), access != .unavailable else {
            throw StatisticsServiceError.accessDenied
        }
    }

    func viewModel() -> CatalogViewModel {
        CatalogViewModel(discoverService: dependencies.seerrDiscoverService,
                         requestService: dependencies.seerrRequestService, mediaService: dependencies.seerrMediaService,
                         cacheIdentity: session.app.cacheIdentity, requestAccess: access)
    }

    func requests() async throws -> (rows: [SeerrRequest], pending: Int?) {
        guard isCurrent, !Task.isCancelled else { throw CancellationError() }
        let service = dependencies.seerrRequestService
        switch access {
        case .unavailable: throw StatisticsServiceError.accessDenied
        case .administrator:
            let latest = try await service.allRequests(filter: .all, take: 7, skip: 0)
            guard isCurrent, !Task.isCancelled else { throw CancellationError() }
            let count = try await service.allRequests(filter: .pending, take: 0, skip: 0)
            try await check()
            return (latest.results, count.pageInfo.results)
        case .personal(let id):
            // Some servers ignore requestedBy. Count only verified rows, before any title lookups.
            var results = [SeerrRequest]()
            var seen = Set<Int>()
            var skip = 0
            for _ in 0..<10 {
                guard isCurrent, !Task.isCancelled else { throw CancellationError() }
                let page = try await service.myRequests(userID: id, take: 100, skip: skip, sort: .added, fresh: true)
                results += page.results.filter { $0.requestedBy?.id == id && seen.insert($0.id).inserted }
                skip += page.results.count
                if skip >= page.pageInfo.results { return (Array(results.prefix(7)), results.count { $0.status == .pendingApproval }) }
                if page.results.isEmpty { break }
            }
            return (Array(results.prefix(7)), nil)
        }
    }

    func reference(_ key: String) -> String {
        ShelfSnapshot.reference("\(user.id)|\(session.app.activeSeerrServer?.id ?? "")|\(key)", owner: owner)
    }

    func requestSnapshot() async throws -> ShelfSnapshot {
        let list = try await requests()
        let received = Date.now
        let model = viewModel()
        guard isCurrent, !Task.isCancelled else { throw CancellationError() }
        var previous: [ShelfSnapshot.Card] = []
        if session.background != nil {
            // The request service already answered. Optional title lookups
            // must not use up the system's remaining time for publishing it.
            previous = session.widgetAccess.storage()?.read(.requests)?.cards ?? []
            _ = await Deadline.race(.seconds(5)) { await model.enrichRequestMetadata(for: list.rows) }
        } else {
            await model.enrichRequestMetadata(for: list.rows)
        }
        guard isCurrent, !Task.isCancelled else { throw CancellationError() }
        var result = ShelfSnapshot(owner: owner, kind: .requests, date: received, pending: list.pending)
        result.cards = list.rows.map { request in
            let id = reference("request-\(request.id)")
            let created = request.createdAt.flatMap(SeerrDate.parse)
            let cached = previous.first { created != nil && $0.id == id && $0.requestedAt == created }
            let name = model.title(for: request) ?? cached?.title ?? "Запрос №\(request.id)"
            let status = NSLocalizedString(SeerrEffectiveRequestBadge(request: request).text, comment: "")
            return .init(id: id, title: String(name.prefix(120)), detail: status, requestedAt: created)
        }
        return result
    }

    func feed() async throws -> MobileSearchPremiere.Feed {
        let feed = await MobileSearchPremiere.upcoming(.section, using: dependencies, profile: session.profile,
                                                        headless: session.isHeadless) { isCurrent }
        guard isCurrent, !Task.isCancelled else { throw CancellationError() }
        guard !feed.visibleItems.isEmpty || !feed.loadFailed else { throw StatisticsServiceError.sourceUnavailable }
        return feed
    }

    func premieres() async throws -> WidgetContent {
        let source = try await feed()
        var content = WidgetContent(value: .init(owner: owner, kind: .premieres))
        let appearance = dependencies.profileSettings.settings(for: session.profile).appearance
        let policy = dependencies.spoilerPolicy(userID: session.profile.userID, appearance: appearance)
        for item in source.visibleItems {
            let card = ShelfSnapshot.Card(id: reference(item.id), title: String(item.title.prefix(120)),
                                          detail: item.episodeDetail(policy: policy).map { String($0.prefix(120)) },
                                          day: item.day)
            let artwork = item.artwork(using: dependencies)
            content.append(card, image: artwork.primary ?? artwork.fallback)
        }
        return content
    }
}
#endif
