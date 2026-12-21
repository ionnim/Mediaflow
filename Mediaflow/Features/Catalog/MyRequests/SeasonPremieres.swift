#if os(iOS) || os(tvOS)
import Foundation
import Observation

extension WatchlistRequestAccount {
    var premiereKey: String {
        "seerr.seenPremieres.\(profile.storageScope).\(serverID).\(userID)"
    }
}

struct SeasonPremiere: Equatable, Identifiable, Sendable {
    let tmdbID: Int
    let title: String
    let year: String?
    let posterPath: String?
    let season: Int
    let day: ReleaseDay
    let onUserWatchlist: Bool?

    // Rescheduling a season does not make it a new announcement.
    var id: String { "\(tmdbID)-\(season)" }
    var media: SeerrMedia { .stub(tmdbID: tmdbID, mediaType: .tv, title: title) }
    var calendarEvent: CatalogReleaseEvent {
        CatalogReleaseEvent(tmdbID: tmdbID, day: day, kind: .premiere(season: season))
    }
    var bookmark: WatchlistTitle? {
        WatchlistTitle(catalog: media, name: title, year: year, posterPath: posterPath)
    }

    static func upcoming(in series: SeerrTVDetail, today: ReleaseDay) -> [Self] {
        guard series.id > 0, !series.name.isEmpty else { return [] }
        var dates: [Int: ReleaseDay] = [:]
        for season in series.seasons ?? [] where season.seasonNumber > 1 {
            dates[season.seasonNumber] = ReleaseDay(season.airDate)
        }
        // The first episode can acquire a date before the season summary does.
        // The next weekly episode of a season already in progress is never a premiere.
        if let next = series.nextEpisodeToAir, let number = next.seasonNumber, number > 1,
           next.episodeNumber == 1, let day = ReleaseDay(next.airDate) {
            dates[number] = day
        }
        return dates.compactMap { number, day in
            guard day > today else { return nil }
            return Self(tmdbID: series.id, title: series.name, year: series.displayYear,
                        posterPath: series.posterPath, season: number, day: day,
                        onUserWatchlist: series.onUserWatchlist)
        }
    }
}

/// In-app announcements share the request panel but never create a request, a
/// system notification or an app badge. Only a deliberate dismissal acknowledges them.
@MainActor
@Observable
final class SeasonPremiereInbox {
    private let preferences: SeerrNotificationPreferences
    private var account: WatchlistRequestAccount?
    private var notices: [SeasonPremiere] = []
    private var remoteSaves: [Int: Bool] = [:]
    // Undo only the stars created by this panel. A previous Seerr save is independent.
    private var addedToSeerr: Set<Int> = []
    private(set) var saving: Set<Int> = []

    init(preferences: SeerrNotificationPreferences) {
        self.preferences = preferences
    }

    func reset() {
        account = nil
        notices = []
        saving = []
        remoteSaves = [:]
        addedToSeerr = []
    }

    func update(_ found: [SeasonPremiere], for owner: WatchlistRequestAccount, today: ReleaseDay) {
        if account != owner { reset() }
        account = owner
        var seen = preferences.seenPremieres(for: owner)
        notices = found.filter { $0.day > today && seen.insert($0.id).inserted }
            .sorted { ($0.day, $0.tmdbID, $0.season) < ($1.day, $1.tmdbID, $1.season) }
    }

    func unseen(for owner: WatchlistRequestAccount?, today: ReleaseDay = ReleaseDay()) -> [SeasonPremiere] {
        guard let owner, owner == account else { return [] }
        return notices.filter { $0.day > today }
    }

    func acknowledge(_ ids: Set<String>, for owner: WatchlistRequestAccount) {
        guard owner == account else { return }
        preferences.markPremieresSeen(ids, for: owner)
        notices.removeAll { ids.contains($0.id) }
        addedToSeerr.formIntersection(notices.map(\.tmdbID))
    }

    func savedInSeerr(_ notice: SeasonPremiere) -> Bool {
        remoteSaves[notice.tmdbID] ?? notice.onUserWatchlist ?? false
    }

    func updateSeerrSave(_ saved: Bool, for notice: SeasonPremiere, owner: WatchlistRequestAccount?) {
        guard let owner, account == owner, notices.contains(where: { $0.id == notice.id }) else { return }
        remoteSaves[notice.tmdbID] = saved
        addedToSeerr.remove(notice.tmdbID)
    }

    func isSaved(_ notice: SeasonPremiere, in state: WatchlistState) -> Bool {
        guard let title = notice.bookmark, state.isSaved(title) else { return false }
        // A failed local removal can be retried without sending a second DELETE.
        return savedInSeerr(notice) || addedToSeerr.contains(notice.tmdbID)
    }

    func setSaved(_ saved: Bool, notice: SeasonPremiere, for owner: WatchlistRequestAccount,
                  isCurrent: () -> Bool, changeRemote: () async throws -> Bool,
                  saveLocal: () throws -> Void) async throws {
        guard account == owner, isCurrent(), notices.contains(notice) else { throw CancellationError() }
        guard saving.insert(notice.tmdbID).inserted else { return }
        defer { if owner == account { saving.remove(notice.tmdbID) } }
        if savedInSeerr(notice) != saved, saved || addedToSeerr.contains(notice.tmdbID) {
            let changed = try await changeRemote()
            guard account == owner, isCurrent() else { throw CancellationError() }
            remoteSaves[notice.tmdbID] = saved
            if saved && changed { addedToSeerr.insert(notice.tmdbID) }
        }
        try saveLocal()
        if !saved { addedToSeerr.remove(notice.tmdbID) }
    }
}

extension DependencyContainer {
    var pendingSeasonPremieres: [SeasonPremiere] {
        guard myRequestsWatcher.isEnabled else { return [] }
        return myRequestsWatcher.premieres.unseen(for: watchlistRequestAccount)
    }

    /// Reuse the full paginated request import. The two Home shelves can be hidden
    /// or truncated and are never the source of truth for eligibility.
    func refreshSeasonPremieres(for account: WatchlistRequestAccount, requested: Set<Int>) async {
        let revision = sessionRegistry.participantsRevision
        @MainActor func current() -> Bool {
            !Task.isCancelled && revision == sessionRegistry.participantsRevision
                && watchlistRequestAccount == account && myRequestsWatcher.isEnabled
        }
        guard current() else { return }
        let profile = account.profile
        let entries = (try? watchlistStore.state(for: profile).changes.filter { $0.title?.type == .series }) ?? []
        var ids = requested.union(entries.compactMap { $0.title?.tmdbID })
        let unresolved = entries.filter { $0.title?.tmdbID == nil }
        if !unresolved.isEmpty {
            let matches = await watchlistLibraryMatches(unresolved, for: profile, onlyPlayedAliases: false)
            ids.formUnion(matches.values.compactMap { $0.item.tmdbID })
        }
        for source in homeSources(activeUserID: profile.userID) {
            var start = 0
            while current() {
                let query = ItemQuery(includeItemTypes: [.series], sortBy: "SortName", sortOrder: "Ascending",
                                      limit: 100, startIndex: start, enableTotalRecordCount: true,
                                      enableUserData: true, enableImages: false, isFavorite: true, fields: "ProviderIds")
                guard let page = try? await source.libraryService.getItems(userID: source.userID, query: query),
                      !page.items.isEmpty else { break }
                ids.formUnion(page.items.compactMap { item in
                    item.type == .series && !item.isVirtual && item.userData?.isFavorite == true ? item.tmdbID : nil
                })
                start += page.items.count
                if start >= page.totalRecordCount { break }
            }
        }

        let service = seerrMediaService
        let today = ReleaseDay()
        var found: [SeasonPremiere] = []
        let candidates = ids.filter { $0 > 0 }.sorted()
        // Keep the shared network pool available to Home and Catalog on cold launch.
        for start in stride(from: 0, to: candidates.count, by: 3) {
            guard current() else { return }
            let batch = candidates[start..<min(start + 3, candidates.count)]
            await withTaskGroup(of: [SeasonPremiere].self) { group in
                for id in batch {
                    group.addTask {
                        guard !Task.isCancelled, let detail = try? await service.tvDetail(tmdbID: id),
                              detail.id == id else { return [] }
                        return await SeasonPremiere.upcoming(in: detail, today: today)
                    }
                }
                for await announcements in group { found += announcements }
            }
        }
        guard current() else { return }
        myRequestsWatcher.premieres.update(found, for: account, today: today)
    }

    func setSeasonPremiereSaved(_ saved: Bool, notice: SeasonPremiere, for account: WatchlistRequestAccount) async throws {
        guard let title = notice.bookmark, watchlistRequestAccount == account else { throw CancellationError() }
        let state = try watchlistStore.state(for: account.profile)
        let inbox = myRequestsWatcher.premieres
        guard saved != inbox.isSaved(notice, in: state) else { return }
        let change = state.premiereChange(title, saved: saved, at: .now)
        let generation = seerrClient.sessionGeneration
        @MainActor func current() -> Bool { watchlistRequestAccount == account && seerrClient.sessionGeneration == generation }
        try await inbox.setSaved(saved, notice: notice, for: account, isCurrent: current) {
            // Some Seerr versions omit onUserWatchlist in TV detail.
            if saved, notice.onUserWatchlist == nil, try await seerrHasSeries(notice.tmdbID, current: current) { return false }
            guard current() else { throw CancellationError() }
            let changed: Bool
            do {
                try await seerrDiscoverService.setWatchlisted(notice.media, saved: saved)
                changed = true
            } catch {
                // A lost reply or another device can leave the list in the desired state.
                guard current(), (try? await seerrHasSeries(notice.tmdbID, current: current)) == saved else { throw error }
                changed = false
            }
            guard current() else { throw CancellationError() }
            NotificationCenter.default.post(name: .seerrWatchlistDidChange, object: nil)
            return changed
        } saveLocal: {
            try commitPremiereChange(change, for: account.profile)
        }
    }

    private func seerrHasSeries(_ id: Int, current: () -> Bool) async throws -> Bool {
        var page = 1
        while current() {
            let result = try await seerrDiscoverService.watchlist(page: page)
            if result.results.contains(where: { $0.mediaType == .tv && $0.tmdbId == id }) { return true }
            if page >= result.totalPages || result.results.isEmpty { return false }
            page += 1
        }
        throw CancellationError()
    }
}
#endif
