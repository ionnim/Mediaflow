import SwiftUI

// MARK: - Per-Row Fetching

extension HomeViewModel {
    /// Next Up returns the unplayed episode. Its place on the timeline comes from
    /// the last episode watched in that series, also used by Recently Watched.
    struct EpisodeHistoryRead: Hashable {
        let scope: String
        let generation: Int
        let playbackRead: Int
        let limit: Int
    }

    func lastEpisodeDates(source: HomeSource, limit: Int) async throws -> [String: String] {
        let count = max(80, limit * 2)
        let key = EpisodeHistoryRead(scope: ProfileKey(serverID: source.serverID, userID: source.userID).storageScope,
                                     generation: loadGeneration, playbackRead: playbackReads[source.serverID] ?? 0, limit: count)
        if let read = episodeHistoryReads[key] { return try await read.value }
        let task = Task {
            let query = ItemQuery(includeItemTypes: [.episode], sortBy: "DatePlayed", sortOrder: "Descending",
                                  limit: count, filters: ["IsPlayed"], fields: "", bypassesResponseCache: true)
            let episodes = try await source.libraryService.getItems(userID: source.userID, query: query).items
            return Dictionary(episodes.compactMap { episode -> (String, String)? in
                guard episode.userData?.played == true, let id = episode.seriesId,
                      let date = episode.userData?.lastPlayedDate, !date.isEmpty else { return nil }
                return (id, date)
            }, uniquingKeysWith: max)
        }
        episodeHistoryReads[key] = task
        defer { episodeHistoryReads[key] = nil }
        return try await task.value
    }

    private func nextEpisodes(_ items: [JellyfinItem], source: HomeSource, limit: Int) async -> [String: HomeRowData.NextEpisode] {
        guard !items.isEmpty else { return [:] }
        let dates = items.contains { $0.seriesId != nil } ? try? await lastEpisodeDates(source: source, limit: limit) : nil
        let previous = rows.first { $0.type == .nextUp }?.nextEpisodes
            ?? rows.first { $0.type == .continueWatching }?.nextEpisodes
        var result: [String: HomeRowData.NextEpisode] = [:]
        for item in items {
            let origin = item.stamped(serverID: source.serverID).originKey
            let date = item.seriesId.flatMap { dates?[$0] } ?? item.userData?.lastPlayedDate
                ?? previous?[origin]?.lastPlayedDate
            result[origin] = .init(lastPlayedDate: date)
        }
        return result
    }

    /// The series an entry below series level belongs to, nil for everything that is already one.
    private func seriesFoldTarget(_ item: JellyfinItem) -> String? {
        switch item.type {
        case .episode, .season: item.seriesId
        default: nil
        }
    }

    /// /Items/Latest (GroupItems default) answers with whatever level of the show its grouping
    /// landed on: a bare Episode when a series gained exactly one, the Season a bulk addition went
    /// into (Jellyfin 12 groups per season), or the Series. Replace both sub-series levels with the
    /// parent series (one batched Ids lookup) and dedupe, so a row titled Latest Shows holds shows
    /// and a tap lands on the series page; on lookup failure fall back to the unfolded items rather
    /// than going empty.
    private func foldIntoSeries(_ items: [JellyfinItem], source: HomeSource) async -> [JellyfinItem] {
        let seriesIDs = items.compactMap(seriesFoldTarget)
        guard !seriesIDs.isEmpty else { return items }

        let query = ItemQuery(
            ids: Array(Set(seriesIDs)),
            fields: JellyfinEndpoint.homeRowFields
        )
        guard let response = try? await source.libraryService.getItems(userID: source.userID, query: query) else {
            return items
        }
        let seriesByID = Dictionary(
            response.items.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        // Fold-local: N seasons or episodes of one series map to N copies of that series item. It is
        // NOT the row's uniqueness guarantee, which lives in HomeRowData's init, because this whole
        // function returns early when the list carries nothing below series level at all.
        var seen = Set<String>()
        var folded: [JellyfinItem] = []
        for item in items {
            let mapped: JellyfinItem
            if let seriesID = seriesFoldTarget(item), let series = seriesByID[seriesID] {
                mapped = series
            } else {
                mapped = item
            }
            if seen.insert(mapped.id).inserted {
                folded.append(mapped)
            }
        }
        return folded
    }

    /// One library's Latest list. An empty answer is read again as the library's first page, newest
    /// first: a server that builds its libraries from remote catalogs can switch `/Items/Latest`
    /// off and answer `[]` for every library while `/Items` still lists them. On Jellyfin an empty
    /// Latest means an empty library, so the second read costs one request there and finds nothing.
    func latestInLibrary(
        source: HomeSource, libraryID: String, includeItemTypes: [ItemType]?, limit: Int
    ) async throws -> [JellyfinItem] {
        let latest = try await source.libraryService.getLatestMedia(
            userID: source.userID, parentID: libraryID, includeItemTypes: includeItemTypes, limit: limit
        )
        guard latest.isEmpty else { return latest }
        let query = ItemQuery(
            parentID: libraryID,
            includeItemTypes: includeItemTypes,
            sortBy: "DateCreated",
            sortOrder: "Descending",
            limit: limit,
            fields: JellyfinEndpoint.homeRowFields
        )
        return (try? await source.libraryService.getItems(userID: source.userID, query: query).items) ?? []
    }

    /// Latest from several libraries at once, in library order (BRW-210: one after another cost a
    /// round trip per library, or two for a library whose Latest answers empty). A failed library
    /// contributes an empty list.
    func latestLists(
        source: HomeSource, libraryIDs: [String], includeItemTypes: [ItemType]?, limit: Int
    ) async -> [[JellyfinItem]] {
        let tasks = libraryIDs.map { id in
            Task { @MainActor in
                (try? await self.latestInLibrary(
                    source: source, libraryID: id, includeItemTypes: includeItemTypes, limit: limit
                )) ?? []
            }
        }
        return await withTaskCancellationHandler {
            var lists: [[JellyfinItem]] = []
            for task in tasks { lists.append(await task.value) }
            return lists
        } onCancel: {
            tasks.forEach { $0.cancel() }
        }
    }

    /// Await the source's own listing. Home fills `myMediaLibraries` from the same task group.
    private func fetchedHomeLibraries(source: HomeSource) async -> [JellyfinLibrary]? {
        let task = librariesTasks[source.serverID] ?? (source.isActive ? librariesTask : nil)
        return await task?.value
    }

    private func homeLibraries(source: HomeSource) async -> [JellyfinLibrary] {
        if let fetched = await fetchedHomeLibraries(source: source) { return fetched }
        return myMediaLibraries.filter { ($0.serverID ?? source.serverID) == source.serverID }
    }

    /// The active server's row, errors read as "no answer", which is what Home has always done.
    func loadRow(config: HomeRowConfig) async -> HomeRowData? {
        (try? await loadRow(config: config, source: sources[0])) ?? nil
    }

    /// One row from one source. Throws, so the combined fan-out can tell a refused token from a
    /// server that is down (upstream #85). nil for the row types this does not fetch.
    func loadRow(config: HomeRowConfig, source: HomeSource, limit: Int? = nil) async throws -> HomeRowData? {
        do {
            let type = config.type
            let items: [JellyfinItem]
            var next: [String: HomeRowData.NextEpisode]?

            switch type {
            case .continueWatching:
                let count = limit ?? 16
                if mergesNextUp {
                    // Combined row: resume items, then Next Up. The two fetches ride concurrently
                    // (upstream #117): every other row in the fan-out issues one call, so a serial
                    // pair made the row at the TOP of Home the last one to paint, for a full extra
                    // round trip. Next Up already excludes resumables server-side
                    // (EnableResumable=false); the id dedupe is belt-and-suspenders. Next Up
                    // failing must not take resume items down (try?), and resume failing takes the
                    // row down as before, cancelling the Next Up call on the way out.
                    let rewatching = HomeRowConfig.enableRewatchingNextUp(scope: homeScope)
                    async let resumeResponse = source.libraryService.getResumeItems(userID: source.userID, mediaType: "Video", limit: count)
                    async let nextUpResponse = source.libraryService.getNextUp(userID: source.userID, seriesID: nil, limit: count, rewatching: rewatching)
                    let response = try await resumeResponse
                    // A failed Next Up read must not undo the transfer just made on Home.
                    // A successful empty response, on the other hand, really clears it.
                    let nextUp: [JellyfinItem]
                    do {
                        nextUp = try await nextUpResponse.items
                    } catch {
                        let previous = playbackRows[config.id]?[source.serverID]?.nextUpItems
                            ?? rows.first { $0.type == .continueWatching }?.nextUpItems ?? []
                        nextUp = previous.filter { ($0.serverID ?? serverID) == source.serverID }
                    }
                    var seen = Set(response.items.map(\.id))
                    let added = nextUp.filter { seen.insert($0.id).inserted }
                    next = await nextEpisodes(added, source: source, limit: count)
                    items = DroppedSeriesStore.filter(
                        response.items + added,
                        serverID: source.serverID, scope: homeScope
                    )
                } else {
                    let resume = try await source.libraryService.getResumeItems(userID: source.userID, mediaType: "Video", limit: count).items
                    items = DroppedSeriesStore.filter(resume, serverID: source.serverID, scope: homeScope)
                }

            case .nextUp:
                let rewatching = HomeRowConfig.enableRewatchingNextUp(scope: homeScope)
                let response = try await source.libraryService.getNextUp(userID: source.userID, seriesID: nil, limit: limit ?? 16, rewatching: rewatching)
                items = DroppedSeriesStore.filter(response.items, serverID: source.serverID, scope: homeScope)
                if limit == nil { next = await nextEpisodes(items, source: source, limit: 16) }

            case .upcoming:
                items = try await loadUpcoming(source: source)

            case .latestMovies:
                // Per movies library, like Latest Shows. Without ParentId, Jellyfin 12 scans the
                // newest Limit*2 items across every library before the type filter applies, so a
                // server whose recent additions are all episodes answers zero movies (upstream #231).
                let libraries = await homeLibraries(source: source)
                let allMovieLibraries = libraries.filter { ($0.collectionType ?? "") == "movies" }
                let movieLibraries = allMovieLibraries.filter {
                    !libraryLayout.isHidden($0, fallbackServerID: source.serverID)
                }
                if !allMovieLibraries.isEmpty, movieLibraries.isEmpty {
                    items = []
                } else if movieLibraries.isEmpty {
                    items = try await source.libraryService.getLatestMedia(
                        userID: source.userID,
                        parentID: nil,
                        includeItemTypes: [.movie],
                        limit: 16
                    )
                } else {
                    let lists = await latestLists(
                        source: source, libraryIDs: movieLibraries.map(\.id), includeItemTypes: [.movie], limit: 16
                    )
                    items = Array(HomeMerger.merge(lists, type: .latestMovies, mergedContinueWatching: false).prefix(16))
                }

            case .latestShows:
                // Per-library fan-out, not one typed aggregate: IncludeItemTypes=Series,Episode filters before grouping, so episode bursts from a few shows crowd out everything else (device reports 2026-06-11). ParentId-only queries group reliably (upstream #12). Round-robin interleave approximates global recency (a grouped entry carries the SERIES' DateCreated, not the new episode's, so it can't sort).
                //
                // Awaited rather than read off `myMediaLibraries`, which the fan-out fills from the
                // same task and therefore cannot have filled yet on the first load of a session:
                // the row took the fallback below every launch and only looked right from the
                // second load on. On Jellyfin 12 the two shapes are not even the same query, they
                // reach different server implementations. With ParentId the server groups per
                // series in SQL and answers one entry per show; without it, the untyped path scans
                // the newest Limit*2 items across every library and groups them in memory, so one
                // bulk import fills the window and the row collapses to the few series inside it.
                let count = limit ?? 16
                let libraries = await homeLibraries(source: source)
                let allShowLibraries = libraries.filter { ($0.collectionType ?? "") == "tvshows" }
                let showLibraries = allShowLibraries.filter {
                    !libraryLayout.isHidden($0, fallbackServerID: source.serverID)
                }
                if !allShowLibraries.isEmpty, showLibraries.isEmpty {
                    // Every shows library is hidden; the aggregate below would bring them back.
                    items = []
                } else if showLibraries.isEmpty {
                    // No shows library, or getLibraries failed: fall back to the typed aggregate, imperfect but better than empty.
                    let latest = try await source.libraryService.getLatestMedia(
                        userID: source.userID,
                        parentID: nil,
                        includeItemTypes: [.series, .episode],
                        limit: count * 4
                    )
                    items = Array(await foldIntoSeries(latest, source: source).prefix(count))
                } else {
                    let lists = await latestLists(
                        source: source, libraryIDs: showLibraries.map(\.id), includeItemTypes: nil, limit: count
                    )
                    var merged: [JellyfinItem] = []
                    let deepest = lists.map(\.count).max() ?? 0
                    for index in 0..<deepest {
                        for list in lists where index < list.count {
                            merged.append(list[index])
                        }
                    }
                    items = Array(await foldIntoSeries(merged, source: source).prefix(count))
                }

            case .allMovies:
                let query = ItemQuery(
                    includeItemTypes: [.movie],
                    sortBy: "SortName",
                    sortOrder: "Ascending",
                    limit: 30,
                    fields: JellyfinEndpoint.homeRowFields
                )
                let response = try await source.libraryService.getItems(userID: source.userID, query: query)
                items = response.items

            case .allSeries:
                let query = ItemQuery(
                    includeItemTypes: [.series],
                    sortBy: "SortName",
                    sortOrder: "Ascending",
                    limit: 30,
                    fields: JellyfinEndpoint.homeRowFields
                )
                let response = try await source.libraryService.getItems(userID: source.userID, query: query)
                items = response.items

            case .favorites:
                let query = MyMediaLibraries.favoritesQuery(limit: limit ?? 30)
                let response = try await source.libraryService.getItems(userID: source.userID, query: query)
                items = response.items

            case .favoriteEpisodes:
                // Series/season/episode sort keeps several favorites of one show adjacent; no
                // foldIntoSeries here, the individual episode is the point of the row.
                let query = ItemQuery(
                    includeItemTypes: [.episode],
                    sortBy: "SeriesSortName,ParentIndexNumber,IndexNumber",
                    sortOrder: "Ascending",
                    limit: 30,
                    isFavorite: true,
                    fields: JellyfinEndpoint.homeRowFields
                )
                let response = try await source.libraryService.getItems(userID: source.userID, query: query)
                items = response.items

            case .topRatedMovies:
                let query = ItemQuery(
                    includeItemTypes: [.movie],
                    sortBy: "CommunityRating",
                    sortOrder: "Descending",
                    limit: limit ?? 20,
                    fields: JellyfinEndpoint.homeRowFields
                )
                let response = try await source.libraryService.getItems(userID: source.userID, query: query)
                items = response.items

            case .topRatedShows, .recentlyReleasedShows:
                guard let libraries = await fetchedHomeLibraries(source: source) else { return nil }
                guard let library = MyMediaLibraries.televisionLibrary(in: libraries),
                      !libraryLayout.isHidden(library, fallbackServerID: source.serverID) else {
                    items = []
                    break
                }

                if type == .topRatedShows {
                    let query = ItemQuery(
                        parentID: library.id,
                        includeItemTypes: [.series],
                        sortBy: "CommunityRating",
                        sortOrder: "Descending",
                        limit: limit ?? 20,
                        fields: JellyfinEndpoint.homeRowFields
                    )
                    items = try await source.libraryService.getItems(userID: source.userID, query: query).items
                } else {
                    // Rank a show by its latest aired episode, then display the parent series.
                    let count = limit ?? 16
                    let response = try await source.libraryService.getItems(
                        userID: source.userID,
                        query: HomeReleaseRowQuery.episodes(parentID: library.id, now: Date(), limit: count * 4)
                    )
                    let aired = HomeReleaseRowQuery.airedOnly(response.items)
                    items = Array(await foldIntoSeries(aired, source: source).prefix(count))
                }

            case .recentlyAdded:
                let query = ItemQuery(
                    includeItemTypes: [.movie, .series],
                    sortBy: "DateCreated",
                    sortOrder: "Descending",
                    limit: limit ?? 20,
                    fields: JellyfinEndpoint.homeRowFields
                )
                let response = try await source.libraryService.getItems(userID: source.userID, query: query)
                items = response.items

            case .recentlyReleasedMovies:
                let response = try await source.libraryService.getItems(
                    userID: source.userID,
                    query: HomeReleaseRowQuery.movies(now: Date(), limit: limit ?? 20)
                )
                items = HomeReleaseRowQuery.airedOnly(response.items)

            case .collections:
                let query = ItemQuery(
                    includeItemTypes: [.boxSet],
                    sortBy: "SortName",
                    sortOrder: "Ascending",
                    limit: 30,
                    fields: JellyfinEndpoint.homeRowFields
                )
                let response = try await source.libraryService.getItems(userID: source.userID, query: query)
                items = response.items

            case .playlists:
                // Over-fetch: audio playlists are dropped below, and Jellyfin has no server-side
                // filter for them that is reliable across versions (MediaType on a Playlist is a
                // computed property, so `MediaTypes=` cannot be counted on).
                let query = ItemQuery(
                    includeItemTypes: [.playlist],
                    sortBy: "SortName",
                    sortOrder: "Ascending",
                    limit: 60,
                    fields: JellyfinEndpoint.homeRowFields
                )
                let response = try await source.libraryService.getItems(userID: source.userID, query: query)
                items = Array(response.items.filter { !$0.isAudioPlaylist }.prefix(30))

            case .libraryLatest:
                // Per-library Latest scoped by parentID alone. Deliberately NO IncludeItemTypes: it would filter before GroupItems grouping, collapsing an episodes-only library to one tile (upstream #12, DrHurt "latest in Series - French only loads 1 item"). ParentId already constrains the library, so the type hint the aggregate rows need (they drop ParentId) is the bug here.
                guard let libraryID = config.libraryID else { return nil }
                if config.collectionType == "boxsets" {
                    items = try await source.libraryService.getItems(
                        userID: source.userID, query: Self.collectionShelfQuery(libraryID: libraryID)
                    ).items
                    break
                }
                // Over-fetch + post-fold cap (latestShows rationale): the fold can dedupe a series against its own episodes, shrinking the row below 16.
                let count = limit ?? 16
                let latest = try await latestInLibrary(
                    source: source, libraryID: libraryID, includeItemTypes: nil, limit: count + count / 2
                )
                items = Array(await foldIntoSeries(latest, source: source).prefix(count))

            case .myMedia, .genres, .discoverProviders, .watchlist:
                return nil
            }

            // Some libraries omit ServerId. Never resolve a secondary's episode
            // against the active session just because its slim DTO omitted it.
            return HomeRowData(
                type: type,
                items: type.isPlaybackRow ? items.map { $0.stamped(serverID: source.serverID) } : items,
                libraryID: config.libraryID,
                libraryName: config.libraryName,
                serverID: source.serverID,
                collectionType: config.collectionType,
                nextEpisodes: next
            )
        }
    }

    /// A collection shelf: the library's own folders in the order the server gives them. No SortBy,
    /// because a server that builds shelves curates that order. Recursive stays on: a box set's
    /// members are linked, not nested, so the scope still answers with the folders alone, and a
    /// non-recursive query is what marks a home-video folder walk to the grid.
    static func collectionShelfQuery(libraryID: String, limit: Int = 30) -> ItemQuery {
        ItemQuery(parentID: libraryID, limit: limit, fields: JellyfinEndpoint.homeRowFields)
    }

    func loadTagRow(type: HomeRowType, russian: Bool = GenreFilter.usesRussian) async -> HomeTagRowData? {
        guard type == .genres else { return nil }
        if surface == .mobileHome {
            guard let input = try? await libraryService.getGenreCatalogSource(userID: userID), !Task.isCancelled else { return nil }
            let genres = FilterCache.shared.prepareGenreCatalog(input, identity: cacheIdentity, russian: russian)
            return HomeTagRowData(type: type, tags: genres.map { TagCardData(genre: $0, backdropURL: nil) })
        }
        let sources = self.sources
        let identity = feedIdentity
        let outcomes = await SourceFanOut.collect(sources, deadline: secondaryDeadline) { source in
            try await source.libraryService.getGenreCatalogSource(userID: source.userID)
        }
        guard !Task.isCancelled, feedIdentity == identity else { return nil }

        var genres: [JellyfinGenre] = []
        // The first source with a genre supplies its artwork. The grid can query all sources.
        var owners: [String: HomeSource] = [:]
        for (source, outcome) in zip(sources, outcomes) {
            let identity = CacheIdentity(serverID: source.serverID, userID: source.userID)
            let catalog: [JellyfinGenre]
            if case .value(let input) = outcome {
                catalog = FilterCache.shared.prepareGenreCatalog(input, identity: identity, russian: russian)
            } else if let cached = FilterCache.shared.genreCatalog(identity: identity, russian: russian) {
                catalog = cached
            } else if source.isActive {
                return nil
            } else {
                continue
            }
            for genre in catalog where GenreFilter.isPrimary(genre.name, russian: russian) {
                genres.append(genre)
                if owners[genre.id] == nil { owners[genre.id] = source }
            }
        }
        let tags = GenreFilter.merge(genres, russian: russian)
        let probeLimit = GenreTilePick.candidateCount
        let probeFields = GenreTilePick.fields(JellyfinEndpoint.homeRowFields)

        let probes = await withTaskGroup(of: (String, [JellyfinItem]).self) { group in
            // The six-request cap keeps artwork queries from filling the HTTP client's queue.
            var iterator = tags.makeIterator()
            func enqueue(_ tag: JellyfinGenre) {
                guard let owner = owners[tag.id] else { return }
                group.addTask {
                    var query = tag.browseQuery(limit: probeLimit)
                    query.sortBy = "Random"
                    query.enableTotalRecordCount = false
                    query.fields = probeFields
                    let items = try? await owner.libraryService.getItems(userID: owner.userID, query: query).items
                    return (tag.id, items ?? [])
                }
            }

            for _ in 0..<6 {
                guard let next = iterator.next() else { break }
                enqueue(next)
            }
            var results: [String: [JellyfinItem]] = [:]
            for await (id, items) in group {
                results[id] = items
                if let next = iterator.next() { enqueue(next) }
            }
            return results
        }
        guard !Task.isCancelled, feedIdentity == identity else { return nil }

        let picks = GenreTilePick.pick(tags: tags, candidates: probes)
        let ignored = picks.values.filter { $0?.id == nil }.count
        if ignored > 0 {
            LogTap.shared.note("[home] Genres filter not applied by the server for \(ignored) of \(picks.count) genre tiles")
        }
        // A genre with no movies or series stays out of the Home shelf.
        let cards: [TagCardData] = tags.compactMap { tag in
            guard let pick = picks[tag.id] else { return nil }
            let backdropURL = pick.flatMap { item in
                imageService.backdropURL(for: item, maxWidth: ImageWidth.wideCard)
                    ?? imageService.posterURL(for: item, maxWidth: ImageWidth.wideCard)
            }
            return TagCardData(genre: tag, backdropURL: backdropURL)
        }
        return HomeTagRowData(type: type, tags: cards)
    }
}
