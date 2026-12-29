import Foundation
import Observation

/// A small snapshot for the shelf. Routes and artwork are resolved using the current session.
struct WatchlistTitle: Codable, Equatable, Sendable {
    struct LibraryItem: Codable, Equatable, Sendable {
        let profile: ProfileKey
        let itemID: String
        let primaryImageTag: String?
    }

    let type: ItemType
    let name: String
    let year: Int?
    let tmdbID: Int?
    let library: LibraryItem?
    let catalogPosterPath: String?

    init?(item: JellyfinItem, profile: ProfileKey, tmdbID: Int? = nil) {
        guard item.type == .movie || item.type == .series, !item.id.isEmpty,
              item.serverID == nil || item.serverID == profile.serverID else { return nil }
        type = item.type
        name = item.name
        year = item.productionYear
        self.tmdbID = (item.tmdbID ?? tmdbID).flatMap { $0 > 0 ? $0 : nil }
        library = LibraryItem(profile: profile, itemID: item.id, primaryImageTag: item.imageTags?.primary)
        catalogPosterPath = nil
    }

    init?(catalog: SeerrMedia, name: String, year: String?, posterPath: String?) {
        guard catalog.id > 0 else { return nil }
        switch catalog.mediaType {
        case .movie: type = .movie
        case .tv: type = .series
        case .person, .unknown: return nil
        }
        self.name = name
        self.year = year.flatMap(Int.init)
        tmdbID = catalog.id
        library = nil
        catalogPosterPath = posterPath
    }

    var aliases: [String] {
        var keys: [String] = []
        if let library {
            keys.append("\(type.rawValue):library:\(library.profile.storageScope):\(library.itemID)")
        }
        if let tmdbAlias { keys.append(tmdbAlias) }
        return keys
    }

    fileprivate var tmdbAlias: String? {
        tmdbID.map { Self.tmdbAlias(type: type, id: $0) }
    }

    fileprivate static func tmdbAlias(type: ItemType, id: Int) -> String {
        "\(type.rawValue):tmdb:\(id)"
    }

    func matchesSavedLibraryItem(_ item: JellyfinItem) -> Bool {
        item.id == library?.itemID && item.type == type && !item.isVirtual
            && (tmdbID == nil || item.tmdbID == nil || item.tmdbID == tmdbID)
    }

    var catalogMedia: SeerrMedia? {
        guard let tmdbID else { return nil }
        return .stub(tmdbID: tmdbID, mediaType: type == .movie ? .movie : .tv, title: name)
    }

    fileprivate var requestDetailsSortKey: [String] {
        [catalogPosterPath.map { "1\($0)" } ?? "0", name, year.map(String.init) ?? ""]
    }
}

struct WatchlistState: Codable, Equatable, Sendable {
    struct Change: Codable, Equatable, Sendable, Identifiable {
        let id: UUID
        var aliases: [String]
        /// A removal keeps its identifiers so a stale device cannot bring the title back.
        let title: WatchlistTitle?
        let changedAt: Date
        /// Missing on existing saves and removals, which have explicit user intent.
        let isRequestImport: Bool?

        fileprivate func isNewer(than other: Self) -> Bool {
            if changedAt != other.changedAt { return changedAt > other.changedAt }
            if (title == nil) != (other.title == nil) { return title == nil }
            return id.uuidString < other.id.uuidString
        }

        fileprivate func winsConflict(with other: Self) -> Bool {
            if (isRequestImport == true) != (other.isRequestImport == true) { return isRequestImport != true }
            if isRequestImport == true,
               (title?.name.isEmpty == true) != (other.title?.name.isEmpty == true) {
                return title?.name.isEmpty == false
            }
            if isRequestImport == true, id == other.id, changedAt == other.changedAt,
               let title, let otherTitle = other.title {
                // Two devices can fill in the same placeholder using different Catalog locales.
                return otherTitle.requestDetailsSortKey.lexicographicallyPrecedes(title.requestDetailsSortKey)
            }
            return isNewer(than: other)
        }
    }

    private(set) var changes: [Change] = []

    /// Removals stay in the sync history but have no card to show on Home.
    var hasSavedTitles: Bool { changes.contains { $0.title != nil } }

    func isSaved(_ title: WatchlistTitle) -> Bool {
        latest(matching: title.aliases)?.title != nil
    }

    mutating func setSaved(_ saved: Bool, title: WatchlistTitle, at date: Date) {
        let existing = latest(matching: title.aliases)
        guard saved != (existing?.title != nil) else { return }
        let change = Change(id: UUID(), aliases: title.aliases, title: saved ? title : nil,
                            changedAt: nextChangeDate(at: date),
                            isRequestImport: nil)
        self = merging(Self(changes: [change]))
    }

    #if os(iOS) || os(tvOS)
    /// Accepting a new season is a new intent even if the series was imported years ago.
    /// Capture just this change at tap time. Seerr can answer several taps out of order.
    func premiereChange(_ title: WatchlistTitle, saved: Bool, at date: Date) -> Self {
        let previous = latest(matching: title.aliases)
        // Keep the original Jellyfin destination and any provider IDs learned since the first save.
        let bookmark = if let saved = previous?.title, saved.library != nil { saved } else { title }
        let change = Change(id: UUID(), aliases: previous?.aliases ?? title.aliases, title: saved ? bookmark : nil,
                            changedAt: nextChangeDate(at: date), isRequestImport: nil)
        return Self(changes: [change])
    }

    /// Only a new movie completion counts. A bookmark on a previously watched movie
    /// is an intent to rewatch it, even when Jellyfin still reports Played.
    @discardableResult
    mutating func removeFinishedMovie(_ movie: WatchlistTitle, at finishedAt: Date) -> Bool {
        movie.type == .movie && removeFinishedTitle(movie, at: finishedAt)
    }

    mutating func removeFinishedTitle(_ title: WatchlistTitle, at finishedAt: Date) -> Bool {
        guard let change = latest(matching: title.aliases),
              let saved = change.title, saved.type == title.type, change.changedAt < finishedAt else { return false }
        if let savedID = saved.tmdbID, let playbackID = title.tmdbID, savedID != playbackID { return false }
        // Carry the ID learned during playback into the removal, including for Seerr imports.
        setSaved(false, title: title, at: finishedAt)
        return true
    }
    #endif

    @discardableResult
    mutating func removeSaved(ids: Set<UUID>, at date: Date) -> Int {
        let changedAt = nextChangeDate(at: date)
        let removals = changes.compactMap { change -> Change? in
            guard change.title != nil, ids.contains(change.id) else { return nil }
            return Change(id: UUID(), aliases: change.aliases, title: nil, changedAt: changedAt, isRequestImport: nil)
        }
        guard !removals.isEmpty else { return 0 }
        self = merging(Self(changes: removals))
        return removals.count
    }

    private func nextChangeDate(at date: Date) -> Date {
        max(date, (changes.first?.changedAt ?? .distantPast).addingTimeInterval(0.001))
    }

    func needsRequestDetails(for title: WatchlistTitle) -> Bool {
        guard let change = latest(matching: title.aliases) else { return false }
        return change.isRequestImport == true && change.title?.name.isEmpty == true
    }

    mutating func importRequests(_ requests: [WatchlistRequest], details: [SeerrMedia] = []) {
        let detailsByKey = Dictionary(details.map { ($0.stableKey, $0) }, uniquingKeysWith: { first, _ in first })
        let imports = requests.compactMap { request -> Change? in
            let media = detailsByKey[request.media.stableKey]
            let title = media.flatMap {
                WatchlistTitle(catalog: $0, name: $0.displayTitle, year: $0.displayYear, posterPath: $0.posterPath)
            } ?? request.title
            if let existing = latest(matching: title.aliases) {
                guard existing.isRequestImport == true, existing.title?.name.isEmpty == true,
                      !title.name.isEmpty else { return nil }
                return Change(id: existing.id, aliases: existing.aliases, title: title,
                              changedAt: existing.changedAt, isRequestImport: true)
            }
            return Change(id: UUID(), aliases: title.aliases, title: title,
                          changedAt: request.createdAt, isRequestImport: true)
        }
        guard !imports.isEmpty else { return }
        self = merging(Self(changes: imports))
    }

    /// Full Jellyfin detail can reveal a TMDB ID absent from the library card used to save it.
    mutating func reconcile(_ title: WatchlistTitle) {
        let aliases = title.aliases
        guard aliases.count > 1, var change = latest(matching: aliases),
              !Set(aliases).isSubset(of: change.aliases) else { return }
        change.aliases = Array(Set(change.aliases).union(aliases)).sorted()
        self = merging(Self(changes: [change]))
    }

    private func latest(matching aliases: [String]) -> Change? {
        changes.first { !Set($0.aliases).isDisjoint(with: aliases) }
    }

    /// Merge per title. Explicit saves and removals take priority over automatic imports.
    /// Aliases can connect earlier records when a library-only save later learns its TMDB ID.
    func merging(_ other: Self) -> Self {
        var merged: [UUID: Change] = [:]
        var idByAlias: [String: UUID] = [:]
        for incoming in changes + other.changes {
            var winner = incoming
            var aliases = Set(incoming.aliases)
            let related = Set(incoming.aliases.compactMap { idByAlias[$0] })
            for id in related {
                guard let change = merged.removeValue(forKey: id) else { continue }
                if change.winsConflict(with: winner) { winner = change }
                aliases.formUnion(change.aliases)
            }
            winner.aliases = aliases.sorted()
            merged[winner.id] = winner
            for alias in aliases { idByAlias[alias] = winner.id }
        }
        return Self(changes: merged.values.sorted { $0.isNewer(than: $1) })
    }
}

struct WatchlistRequest: Sendable {
    let media: SeerrMedia
    let title: WatchlistTitle
    let createdAt: Date

    static func titles(in requests: [SeerrRequest], userID: Int) -> [Self] {
        var seen = Set<String>()
        return requests.compactMap { request in
            guard request.requestedBy?.id == userID, let media = request.catalogMedia,
                  let title = WatchlistTitle(catalog: media, name: "", year: nil, posterPath: nil),
                  seen.insert(media.stableKey).inserted else { return nil }
            return Self(media: media, title: title, createdAt: request.createdAt.flatMap(ISODateParser.parse) ?? .distantPast)
        }
    }
}

#if os(iOS) || os(tvOS)
struct WatchlistRequestAccount: Equatable {
    let profile: ProfileKey
    let serverID: String
    let userID: Int
}

enum WatchlistFinale {
    /// Lack of a next-up suggestion is not proof: the user may have disabled
    /// autoplay, or the next episode lookup may have failed.
    static func confirmed(_ episode: JellyfinItem, seasons: JellyfinItemsResponse,
                          episodes: JellyfinItemsResponse) -> Bool {
        guard episode.type == .episode, !episode.isVirtual, let seasonID = episode.seasonId,
              let number = episode.parentIndexNumber, number > 0,
              let index = episode.indexNumber, index > 0,
              seasons.items.count == seasons.totalRecordCount, episodes.items.count == episodes.totalRecordCount,
              seasons.items.allSatisfy({ $0.type == .season && $0.indexNumber != nil }),
              seasons.items.contains(where: { $0.id == seasonID && $0.indexNumber == number && !$0.isVirtual }),
              episodes.items.allSatisfy({ $0.type == .episode && $0.indexNumber != nil }),
              episodes.items.contains(where: { $0.id == episode.id && $0.indexNumber == index && !$0.isVirtual })
        else { return false }
        return EpisodeSuccession.season(after: seasonID, in: seasons.items) == nil
            && EpisodeSuccession.next(after: episode, in: episodes.items, includingVirtual: true) == nil
    }

    static func hasMoreEpisodes(after episode: JellyfinItem, in catalog: SeerrTVDetail,
                                today: ReleaseDay = ReleaseDay()) -> Bool {
        guard let season = episode.parentIndexNumber, let number = episode.indexNumber else { return true }
        if let next = catalog.nextEpisodeToAir, next.seasonNumber == season, next.episodeNumber > number { return true }
        return (catalog.seasons ?? []).contains { candidate in
            if candidate.seasonNumber == season { return (candidate.episodeCount ?? 0) > number }
            // A newer season may already be airing before Jellyfin gets its first file.
            guard candidate.seasonNumber > season, let premiere = ReleaseDay(candidate.airDate) else { return false }
            return premiere <= today
        }
    }
}

/// Foreground notifications can arrive in quick succession (Control Center, app switching).
/// Only a complete import can suppress another automatic refresh. Explicit changes always win.
struct WatchlistImportPolicy {
    private var account: WatchlistRequestAccount?
    private var running = false
    private var completed: ContinuousClock.Instant?

    mutating func begin(_ next: WatchlistRequestAccount?, foreground: Bool,
                        now: ContinuousClock.Instant = .now) -> Bool {
        if foreground, let next, account == next,
           running || completed.map({ now - $0 < .seconds(60) }) == true {
            return false
        }
        account = next
        running = next != nil
        completed = nil
        return true
    }

    mutating func finish(success: Bool, now: ContinuousClock.Instant = .now) {
        running = false
        completed = success ? now : nil
    }
}
#endif

struct WatchlistLibraryMatch {
    let profile: ProfileKey
    let item: JellyfinItem

    static var query: ItemQuery {
        ItemQuery(includeItemTypes: [.movie, .series], enableTotalRecordCount: false,
                  enableUserData: true, fields: "ProviderIds,SortName")
    }
}

@MainActor
@Observable
final class WatchlistStore {
    private(set) var revision = 0
    @ObservationIgnored private var cache: [ProfileKey: WatchlistState] = [:]
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func state(for profile: ProfileKey) throws -> WatchlistState {
        _ = revision
        if let state = cache[profile] { return state }
        let state = try defaults.data(forKey: key(for: profile))
            .map { try JSONDecoder().decode(WatchlistState.self, from: $0) } ?? WatchlistState()
        cache[profile] = state
        return state
    }

    /// Publish only once the next snapshot has encoded and been written.
    @discardableResult
    func replace(_ state: WatchlistState, for profile: ProfileKey) throws -> Bool {
        guard state != (try self.state(for: profile)) else { return false }
        defaults.set(try JSONEncoder().encode(state), forKey: key(for: profile))
        cache[profile] = state
        revision += 1
        return true
    }

    func invalidateCache() {
        cache.removeAll()
        revision += 1
    }

    private func key(for profile: ProfileKey) -> String {
        "watchlist.v1.\(profile.storageScope)"
    }
}

enum WatchlistDestination: Identifiable {
    case library(JellyfinItem)
    case catalog(SeerrMedia)

    var id: String {
        switch self {
        case .library(let item): "library-\(item.originKey)"
        case .catalog(let media): "catalog-\(media.stableKey)"
        }
    }
}

extension DependencyContainer {
    #if os(iOS) || os(tvOS)
    var watchlistRequestAccount: WatchlistRequestAccount? {
        guard let appState, appState.isAuthenticated, let profile = activeProfileKey,
              appState.activeSeerrProfile == ProfileRef(serverID: profile.serverID, userID: profile.userID),
              let serverID = appState.activeSeerrServer?.id, seerrClient.serverID == serverID,
              let userID = myRequestsSeerrUserID else { return nil }
        return WatchlistRequestAccount(profile: profile, serverID: serverID, userID: userID)
    }

    @discardableResult
    func recordWatchlistRequests(_ requests: [WatchlistRequest], details: [SeerrMedia] = [],
                                 for account: WatchlistRequestAccount) -> Bool {
        guard !Task.isCancelled, watchlistRequestAccount == account else { return false }
        guard !requests.isEmpty else { return true }
        do {
            var state = try watchlistStore.state(for: account.profile)
            state.importRequests(requests, details: details)
            try commitWatchlistChange(state, for: account.profile)
            return true
        } catch {
            // The shelf reports a failed read without touching the stored copy.
            return false
        }
    }

    func commitPremiereChange(_ change: WatchlistState, for profile: ProfileKey) throws {
        guard isCurrentWatchlistProfile(profile) else { throw CancellationError() }
        let latest = try watchlistStore.state(for: profile)
        try commitWatchlistChange(latest.merging(change), for: profile)
    }

    /// Backfill past requests even if the Home requests row is hidden or limited to its preview.
    func refreshWatchlistRequests(for account: WatchlistRequestAccount, requestedSeries: inout Set<Int>) async -> Bool {
        var skip = 0
        var complete = true
        while !Task.isCancelled, watchlistRequestAccount == account {
            guard let page = try? await seerrRequestService.myRequests(userID: account.userID, take: 50, skip: skip, sort: .added),
                  !Task.isCancelled, watchlistRequestAccount == account else { return false }
            if page.results.isEmpty { return complete && skip >= page.pageInfo.results }
            let requests = WatchlistRequest.titles(in: page.results, userID: account.userID)
            // A previously requested series still qualifies after removal from the local list.
            requestedSeries.formUnion(requests.compactMap { $0.media.mediaType == .tv ? $0.media.id : nil })
            guard recordWatchlistRequests(requests, for: account),
                  let state = try? watchlistStore.state(for: account.profile) else { return false }
            let pending = requests.filter { state.needsRequestDetails(for: $0.title) }
            let service = seerrMediaService
            // Leave room in the shared HTTP pool for the visible Catalog and Home.
            for start in stride(from: 0, to: pending.count, by: 3) {
                guard !Task.isCancelled, watchlistRequestAccount == account else { return false }
                let batch = pending[start..<min(start + 3, pending.count)]
                let details = await withTaskGroup(of: SeerrMedia?.self, returning: [SeerrMedia].self) { group in
                    for request in batch {
                        group.addTask { try? await service.details(forRequest: request.media) }
                    }
                    var details: [SeerrMedia] = []
                    for await result in group {
                        if let result { details.append(result) }
                    }
                    return details
                }
                if details.count != batch.count { complete = false }
                if !details.isEmpty, !recordWatchlistRequests(Array(batch), details: details, for: account) { return false }
            }
            skip += page.results.count
            if skip >= page.pageInfo.results { return complete }
        }
        return false
    }

    func watchlistFilterFacets(_ sources: Set<ProfileKey>, for profile: ProfileKey) async -> LibraryFacets? {
        let scope = FacetScope(query: WatchlistLibraryMatch.query)
        let sources = sources.union([profile]).compactMap { source -> HomeSource? in
            guard let session = watchlistSession(for: source) else { return nil }
            return HomeSource(serverID: source.serverID, serverName: "", userID: source.userID,
                              libraryService: session.libraryService, isActive: source == profile)
        }
        let outcomes = await SourceFanOut.collect(sources, deadline: .seconds(4)) { source in
            try await source.libraryService.getFilterFacets(userID: source.userID, scope: scope)
        }
        guard !Task.isCancelled, isCurrentWatchlistProfile(profile) else { return nil }
        let facets = zip(sources, outcomes).compactMap { source, outcome -> (serverID: String, facets: ServerFacets)? in
            guard case .value(var fresh) = outcome else { return nil }
            let input = GenreCatalogSource(originals: fresh.genreSources, taggedGenres: GenreFilter.taggedGenres(in: fresh.tags))
            fresh.genreCatalog = input.catalog()
            return (source.serverID, fresh)
        }
        return facets.isEmpty ? nil : LibraryFacets.merge(facets)
    }

    func watchlistLibraryMatches(_ entries: [WatchlistState.Change], for profile: ProfileKey,
                                 onlyPlayedAliases: Bool) async -> [UUID: WatchlistLibraryMatch] {
        var matches = await savedLibraryMatches(entries, for: profile, query: WatchlistLibraryMatch.query)
        let candidates = entries.compactMap { entry -> (String, UUID)? in
            guard matches[entry.id] == nil, let alias = entry.title?.tmdbAlias else { return nil }
            return (alias, entry.id)
        }
        let aliases = await watchlistAliasItems(Set(candidates.map(\.0)), for: profile, onlyPlayed: onlyPlayedAliases)
        for (alias, id) in candidates {
            if let item = aliases[alias] { matches[id] = WatchlistLibraryMatch(profile: profile, item: item) }
        }
        return matches
    }

    func filteredWatchlistIDs(_ matches: [UUID: WatchlistLibraryMatch], selection: LibraryFilterSelection,
                              facets: LibraryFacets?, for profile: ProfileKey) async -> Set<UUID> {
        var filtered: Set<UUID> = []
        for (source, matches) in Dictionary(grouping: matches, by: { $0.value.profile }) {
            let serverFacets = facets?.byServer[source.serverID]
            let fallback = serverFacets == nil ? facets?.fallbackGenreNames(for: selection.genres) : nil
            guard let query = selection.applied(to: WatchlistLibraryMatch.query, facets: serverFacets,
                                                genreFallback: fallback) else { continue }
            let items = await watchlistItems(ids: matches.map { $0.value.item.id }, from: source,
                                             query: query, for: profile)
            for (id, match) in matches where items[match.item.id]?.type == match.item.type {
                filtered.insert(id)
            }
        }
        return filtered
    }

    /// Catalog titles can use a different locale, so only matching media type and provider ID count.
    private func watchlistAliasItems(_ aliases: Set<String>, for profile: ProfileKey,
                                     onlyPlayed: Bool) async -> [String: JellyfinItem] {
        guard let session = watchlistSession(for: profile) else { return [:] }
        let pageSize = 150
        var unmatched = aliases
        var matches: [String: JellyfinItem] = [:]
        var offset = 0
        while !unmatched.isEmpty {
            guard !Task.isCancelled, isCurrentWatchlistProfile(profile) else { return [:] }
            var query = WatchlistLibraryMatch.query
            query.sortBy = "SortName"
            query.sortOrder = "Ascending"
            query.limit = pageSize
            query.startIndex = offset
            if onlyPlayed { query.filters = ["IsPlayed"] }
            guard let page = try? await session.libraryService.getItems(userID: profile.userID, query: query),
                  !Task.isCancelled, isCurrentWatchlistProfile(profile),
                  watchlistSession(for: profile) === session else { break }
            for item in page.items where !item.isVirtual && (!onlyPlayed || item.userData?.played == true) {
                guard let tmdbID = item.tmdbID else { continue }
                let alias = WatchlistTitle.tmdbAlias(type: item.type, id: tmdbID)
                if unmatched.remove(alias) != nil { matches[alias] = item }
            }
            if page.items.count < pageSize { break }
            offset += page.items.count
        }
        return matches
    }

    func watchlistMovieDidFinish(_ item: JellyfinItem, from source: ProfileKey, for profile: ProfileKey) {
        guard activeProfileKey == profile, source.serverID != profile.serverID || source == profile,
              HomeRowConfig.autoRemoveWatchedMovies(scope: profile.storageScope),
              !item.isVirtual, let movie = WatchlistTitle(item: item, profile: source) else { return }
        do {
            var state = try watchlistStore.state(for: profile)
            if state.removeFinishedMovie(movie, at: .now) {
                try commitWatchlistChange(state, for: profile)
            }
        } catch {
            LogTap.shared.note("[Watchlist] Could not update the list after playback.")
        }
    }

    @discardableResult
    func watchlistEpisodeDidFinish(_ episode: JellyfinItem, from source: ProfileKey, for profile: ProfileKey,
                                   finishedAt: Date = .now) -> Task<Void, Never>? {
        guard activeProfileKey == profile, source.serverID != profile.serverID || source == profile,
              episode.type == .episode, !episode.isVirtual, episode.serverID == nil || episode.serverID == source.serverID,
              let seriesID = episode.seriesId, !seriesID.isEmpty, let seasonID = episode.seasonId,
              (episode.parentIndexNumber ?? 0) > 0, (episode.indexNumber ?? 0) > 0,
              HomeRowConfig.autoRemoveWatchedMovies(scope: profile.storageScope),
              let state = try? watchlistStore.state(for: profile),
              state.changes.contains(where: { $0.title?.type == .series }),
              let session = watchlistSession(for: source) else { return nil }
        let account = watchlistRequestAccount
        return Task(priority: .utility) {
            @MainActor func stillCurrent() -> Bool {
                !Task.isCancelled && isCurrentWatchlistProfile(profile) && watchlistSession(for: source) === session
                    && HomeRowConfig.autoRemoveWatchedMovies(scope: profile.storageScope)
            }
            do {
                guard stillCurrent() else { return }
                let service = session.itemService
                let parent = try await service.getItemDetail(userID: source.userID, itemID: seriesID)
                guard stillCurrent(), parent.id == seriesID, parent.type == .series, !parent.isVirtual,
                      let title = WatchlistTitle(item: parent, profile: source), state.isSaved(title) else { return }
                let episodes = try await service.getEpisodes(seriesID: seriesID, seasonID: seasonID, userID: source.userID)
                guard stillCurrent(), EpisodeSuccession.next(after: episode, in: episodes.items, includingVirtual: true) == nil else { return }
                let seasons = try await service.getSeasons(seriesID: seriesID, userID: source.userID)
                guard stillCurrent(), WatchlistFinale.confirmed(episode, seasons: seasons, episodes: episodes) else { return }
                guard watchlistRequestAccount == account else { return }
                if let account, let id = title.tmdbID {
                    let catalog = try await seerrMediaService.tvDetail(tmdbID: id)
                    guard stillCurrent(), watchlistRequestAccount == account, catalog.id == id,
                          !WatchlistFinale.hasMoreEpisodes(after: episode, in: catalog) else { return }
                }
                // Reread after the lookups. A fresh save made in the meantime must survive.
                var latest = try watchlistStore.state(for: profile)
                if latest.removeFinishedTitle(title, at: finishedAt) {
                    try commitWatchlistChange(latest, for: profile)
                }
            } catch {
                LogTap.shared.note("[Watchlist] Could not confirm or save series completion.")
            }
        }
    }

    /// Cleanup and both watch filters use Jellyfin's explicit played flag, including whole series.
    func watchedWatchlistIDs(_ entries: [WatchlistState.Change], for profile: ProfileKey) async -> Set<UUID> {
        let matches = await watchlistLibraryMatches(entries, for: profile, onlyPlayedAliases: true)
        return Set(matches.compactMap { $0.value.item.userData?.played == true ? $0.key : nil })
    }

    func removeWatchedFromWatchlist(for profile: ProfileKey) async throws -> Int {
        guard isCurrentWatchlistProfile(profile) else { throw CancellationError() }
        let entries = try watchlistStore.state(for: profile).changes.filter { $0.title != nil }
        let watched = await watchedWatchlistIDs(entries, for: profile)
        try Task.checkCancellation()
        guard isCurrentWatchlistProfile(profile) else { throw CancellationError() }

        // A title saved again while checking Jellyfin has a new change ID and stays saved.
        return try removeWatchlistEntries(watched, for: profile)
    }
    #endif

    /// Verify the original server, profile and item in batches. Widgets should never
    /// scan the rest of the library or substitute a different edition by provider ID.
    func savedLibraryMatches(_ entries: [WatchlistState.Change], for profile: ProfileKey,
                             query: ItemQuery, headless: Bool = false) async -> [UUID: WatchlistLibraryMatch] {
        let links = Dictionary(grouping: entries.compactMap { entry in
            entry.title?.library.map { (entry: entry, library: $0) }
        }, by: { $0.library.profile })
        var matches: [UUID: WatchlistLibraryMatch] = [:]
        for (source, links) in links {
            let items = await watchlistItems(ids: links.map(\.library.itemID), from: source, query: query,
                                             for: profile, headless: headless)
            for (entry, link) in links {
                guard let item = items[link.itemID], entry.title?.matchesSavedLibraryItem(item) == true else { continue }
                matches[entry.id] = WatchlistLibraryMatch(profile: source, item: item)
            }
        }
        return matches
    }

    private func watchlistItems(ids: [String], from source: ProfileKey, query: ItemQuery,
                                for profile: ProfileKey, headless: Bool = false) async -> [String: JellyfinItem] {
        guard let session = watchlistSession(for: source) else { return [:] }
        var matches: [String: JellyfinItem] = [:]
        let batchSize = 50
        for start in stride(from: 0, to: ids.count, by: batchSize) {
            guard !Task.isCancelled, isCurrentWatchlistProfile(profile, headless: headless) else { return [:] }
            var query = query
            query.ids = Array(ids[start..<min(start + batchSize, ids.count)])
            guard let response = try? await session.libraryService.getItems(userID: source.userID, query: query),
                  !Task.isCancelled, isCurrentWatchlistProfile(profile, headless: headless),
                  watchlistSession(for: source) === session else { continue }
            for item in response.items where !item.isVirtual { matches[item.id] = item }
        }
        return matches
    }

    private func isCurrentWatchlistProfile(_ profile: ProfileKey, headless: Bool = false) -> Bool {
        matchesReadProfile(profile, headless: headless) && isActiveProfile(ProfileRef(serverID: profile.serverID, userID: profile.userID))
    }

    @discardableResult
    func removeWatchlistEntries(_ ids: Set<UUID>, for profile: ProfileKey) throws -> Int {
        guard activeProfileKey == profile else { return 0 }
        var state = try watchlistStore.state(for: profile)
        let removed = state.removeSaved(ids: ids, at: .now)
        if removed > 0 { try commitWatchlistChange(state, for: profile) }
        return removed
    }

    func setWatchlisted(_ saved: Bool, title: WatchlistTitle, for profile: ProfileKey) throws {
        guard activeProfileKey == profile else { return }
        if saved, let library = title.library, watchlistSession(for: library) == nil {
            throw APIError.unauthorized(message: nil)
        }
        var state = try watchlistStore.state(for: profile)
        state.setSaved(saved, title: title, at: .now)
        try commitWatchlistChange(state, for: profile)
    }

    func reconcileWatchlistTitle(_ title: WatchlistTitle, for profile: ProfileKey) {
        guard activeProfileKey == profile, title.library != nil, title.tmdbID != nil else { return }
        do {
            var state = try watchlistStore.state(for: profile)
            state.reconcile(title)
            try commitWatchlistChange(state, for: profile)
        } catch {
            // A failed decode must leave the saved copy intact. The shelf can show the read error.
        }
    }

    private func commitWatchlistChange(_ state: WatchlistState, for profile: ProfileKey) throws {
        if try watchlistStore.replace(state, for: profile) {
            (cloudSync as? CloudSyncService)?.uploadProfileIfChanged(.watchlist, profile)
        }
    }

    func watchlistSession(for library: WatchlistTitle.LibraryItem) -> ServerSession? {
        watchlistSession(for: library.profile)
    }

    private func watchlistSession(for profile: ProfileKey) -> ServerSession? {
        guard let session = sessionRegistry.resolve(serverID: profile.serverID),
              session.server?.id == profile.serverID, session.userID == profile.userID else { return nil }
        return session
    }

    func canOpenWatchlistCatalog(for profile: ProfileKey) -> Bool {
        guard let appState, appState.profileKey == profile, appState.isSeerrConnected,
              appState.activeSeerrProfile == activeProfileRef() else { return false }
        return !appearancePreferences.isTabHidden(.catalog)
    }

    /// A vanished library item stays saved. Open an exact Catalog identity if this profile has
    /// access to it, or let the shelf show its unavailable state.
    func watchlistDestination(for title: WatchlistTitle, profile: ProfileKey) async -> WatchlistDestination? {
        guard !Task.isCancelled, activeProfileKey == profile else { return nil }
        #if os(iOS) || os(tvOS)
        // A Catalog-only save already has an exact destination. Its detail page handles
        // newly available files, so do not search Jellyfin twice before showing the page.
        if title.library == nil, canOpenWatchlistCatalog(for: profile), let media = title.catalogMedia {
            return .catalog(media)
        }
        #endif
        if let library = title.library, let session = watchlistSession(for: library) {
            let item = try? await session.itemService.getItemDetail(userID: library.profile.userID, itemID: library.itemID)
            guard !Task.isCancelled, activeProfileKey == profile else { return nil }
            if let item, watchlistSession(for: library) === session, title.matchesSavedLibraryItem(item) {
                return .library(item.stamped(serverID: library.profile.serverID))
            }
        }
        let active = sessionRegistry.active
        if let tmdbID = title.tmdbID, active.server?.id == profile.serverID, active.userID == profile.userID {
            let match = try? await active.itemService.findByProviderIDs(
                userID: profile.userID, tmdbID: tmdbID, tvdbID: nil, imdbID: nil,
                includeItemTypes: [title.type], searchTerm: title.name.isEmpty ? nil : title.name
            )
            guard !Task.isCancelled, activeProfileKey == profile else { return nil }
            if let match, match.type == title.type, match.tmdbID == tmdbID, !match.isVirtual {
                return .library(match.stamped(serverID: profile.serverID))
            }
        }
        guard canOpenWatchlistCatalog(for: profile), let media = title.catalogMedia else { return nil }
        return .catalog(media)
    }
}
