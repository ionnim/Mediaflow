import Foundation

/// A snapshot of one user's video libraries. Series and season records provide the favourite
/// flags and series genres that Jellyfin does not copy to each episode. No admin API is used.
struct LibraryChannelCatalog {
    private var videos: [String: LibraryChannelVideo] = [:]
    var libraryItems: [JellyfinItem] { videos.values.map(\.item) }
    private var libraryIDs: [String: Set<String>] = [:]
    private var folderNames: [String: String] = [:]
    private var seriesGenres: [String: Set<String>] = [:]
    private var seriesItems: [String: JellyfinItem] = [:]
    private var episodesBySeries: [String: [LibraryChannelVideo]] = [:]
    private var favoriteIDs = Set<String>()
    private var archivedLineups: [String: [String]] = [:]
    private(set) var usesUnratedExamples = false
    private(set) var options: [LibraryChannelOption] = []
    private(set) var themes: [LibraryChannel] = []
    private(set) var pickerTitles: [JellyfinItem] = []

    static let retiredPresetIDs: Set<String> = ["example.animation", "example.movies", "example.family"]
    static let fantasyID = "example.adventure"
    static let fantasyName = "Фантастика"
    static let seriesID = "example.episodes"

    static func load(profile: ProfileKey, service: any JellyfinLibraryServiceProtocol, sharedETV: Bool = false) async throws -> Self {
        let source = HomeSource(serverID: profile.serverID, serverName: "", userID: profile.userID,
                                libraryService: service, isActive: true)
        let libraries = try await service.getLibraries(userID: profile.userID)
        var catalog = Self()
        for library in libraries {
            switch library.collectionType?.lowercased() {
            case "music", "books", "photos", "playlists", "boxsets", "livetv":
                continue
            default:
                break
            }
            let query = ItemQuery(parentID: library.id, includeItemTypes: [.movie, .series, .season, .episode, .video],
                                  sortBy: "SortName", sortOrder: "Ascending",
                                  fields: "Genres,OriginalTitle,ProductionLocations,Tags,ProviderIds")
            let items = try await FilteredGridView.loadTitlePages(source: source, query: query)
            catalog.insert(items, from: library)
        }
        try Task.checkCancellation()
        catalog.finish(sharedETV: sharedETV)
        return catalog
    }

    static func fetchFavoriteIDs(profile: ProfileKey, service: any JellyfinLibraryServiceProtocol) async throws -> Set<String> {
        let source = HomeSource(serverID: profile.serverID, serverName: "", userID: profile.userID,
                                libraryService: service, isActive: true)
        let query = ItemQuery(includeItemTypes: [.movie, .series, .season, .episode, .video],
                              sortBy: "SortName", sortOrder: "Ascending", isFavorite: true, fields: "")
        let favorites = try await FilteredGridView.loadTitlePages(source: source, query: query)
        return Set(favorites.map(\.id))
    }

    mutating func replaceFavorites(with ids: Set<String>) -> Bool {
        guard favoriteIDs != ids else { return false }
        favoriteIDs = ids
        return true
    }

    mutating func insert(_ items: [JellyfinItem], from library: JellyfinLibrary) {
        var ids = Set<String>()
        for item in items {
            if item.userData?.isFavorite == true { favoriteIDs.insert(item.id) }
            if item.type == .series || item.type == .season {
                if item.type == .series {
                    seriesGenres[item.id] = Set(item.genres ?? [])
                    seriesItems[item.id] = item
                }
            } else if let video = LibraryChannelVideo(item) {
                videos[item.id] = video
                ids.insert(item.id)
            }
        }
        if !ids.isEmpty {
            libraryIDs[library.id] = ids
            folderNames[library.id] = library.name
        }
    }

    func genres(of item: JellyfinItem) -> Set<String> {
        (seriesGenres[item.seriesId ?? ""] ?? []).union(item.genres ?? [])
    }

    func matches(_ source: LibraryChannelSource) -> [LibraryChannelVideo] {
        switch source {
        case .all:
            return Array(videos.values)
        case .favorites:
            return videos.values.filter { video in
                let item = video.item
                return favoriteIDs.contains(item.id) ||
                    item.seriesId.map(favoriteIDs.contains) == true ||
                    item.seasonId.map(favoriteIDs.contains) == true
            }
        case .movies:
            return videos.values.filter { $0.item.type == .movie }
        case .episodes:
            return videos.values.filter { $0.item.type == .episode }
        case .library(let id):
            return (libraryIDs[id] ?? []).compactMap { videos[$0] }
        case .genres(let names):
            let allowed = Set(names)
            return videos.values.filter { !genres(of: $0.item).isDisjoint(with: allowed) }
        case .series(let id):
            return videos.values.filter { $0.item.seriesId == id }
        case .titles(let ids):
            let selections = ids.map { id in
                episodesBySeries[id] ?? videos[id].map { [$0] } ?? []
            }
            var rounds = Array(repeating: [LibraryChannelVideo](), count: selections.map(\.count).max() ?? 0)
            for selection in selections {
                for (round, video) in selection.enumerated() { rounds[round].append(video) }
            }
            return rounds.flatMap { $0 }
        case .lineup(let ids), .collection(_, _, let ids):
            return ids.compactMap { videos[$0] }
        case .item(let id):
            return videos[id].map { [$0] } ?? []
        case .automatic:
            // The common film limit is evaluated for the entire channel lineup.
            return []
        }
    }

    var pickerFavorites: Set<String> {
        favoriteIDs.union(matches(.favorites).compactMap { $0.item.seriesId })
    }

    func sourceName(_ source: LibraryChannelSource) -> String? {
        switch source {
        case .library(let id): folderNames[id]
        case .item(let id): videos[id]?.item.name
        case .series(let id): seriesItems[id]?.name ?? episodesBySeries[id]?.first?.item.seriesName
        default: options.first { $0.source == source }?.name
        }
    }

    static func russianGenreName(_ name: String) -> String? {
        guard !GenreFilter.isHidden(name) else { return nil }
        let label = GenreFilter.displayName(name, russian: true)
        guard label.range(of: #"\p{Cyrillic}"#, options: .regularExpression) != nil,
              label.range(of: #"\p{Latin}"#, options: .regularExpression) == nil else { return nil }
        return label
    }

    mutating func finish(sharedETV: Bool = false) {
        archivedLineups = sharedETV ? [:] : OwnerChannelImport.archivedLineups(items: libraryItems)
        let hasMovies = videos.values.contains { $0.item.type == .movie }
        let hasEpisodes = videos.values.contains { $0.item.type == .episode }
        var grouped: [String: [LibraryChannelVideo]] = [:]
        for video in videos.values where video.item.type == .episode {
            if let seriesID = video.item.seriesId { grouped[seriesID, default: []].append(video) }
        }
        episodesBySeries = grouped.mapValues { episodes in
            episodes.sorted {
                ($0.item.parentIndexNumber ?? 0, $0.item.indexNumber ?? 0, $0.item.id) <
                ($1.item.parentIndexNumber ?? 0, $1.item.indexNumber ?? 0, $1.item.id)
            }
        }
        let shows = episodesBySeries.compactMap { id, episodes -> JellyfinItem? in
            if let item = seriesItems[id] { return item }
            guard let first = episodes.first?.item, let title = first.seriesName else { return nil }
            return JellyfinItem(id: id, name: title, type: .series, genres: first.genres,
                                primaryImageTag: first.seriesPrimaryImageTag, serverID: first.serverID)
        }
        pickerTitles = RussianLibraryTitles.sorted(videos.values.map(\.item).filter { $0.type == .movie } + shows,
                                                   descending: false)
        let genres = Set(videos.values.filter { $0.item.type == .movie || $0.item.type == .episode }
            .flatMap { self.genres(of: $0.item) })
        var groupedGenres: [String: [String]] = [:]
        for raw in genres {
            guard let label = Self.russianGenreName(raw) else { continue }
            groupedGenres[label, default: []].append(raw)
        }
        options = []
        if hasMovies { options.append(.init(source: .movies, name: "Фильмы", symbol: "film.fill")) }
        if hasEpisodes { options.append(.init(source: .episodes, name: "Телешоу", symbol: "tv.fill")) }
        let genreLabels = groupedGenres.keys.sorted {
            $0.compare($1, options: .caseInsensitive, locale: Locale(identifier: "ru")) == .orderedAscending
        }
        options += genreLabels.map { .init(source: .genres(groupedGenres[$0, default: []].sorted()), name: $0,
                                            symbol: "tag.fill") }

        usesUnratedExamples = hasMovies && !videos.values.contains { $0.item.type == .movie && ($0.item.communityRating ?? 0) > 0 }
        let eligibleMovies = videos.values.filter { video in
            video.item.type == .movie && (usesUnratedExamples || (video.item.communityRating ?? 0) > 6)
        }
        let movieGenres = Set(eligibleMovies.flatMap { $0.item.genres ?? [] })
        let fantasyGenres = movieGenres.filter { Self.fantasyGenres.contains($0.lowercased()) }.sorted()
        var suggestions: [LibraryChannel] = []
        if !fantasyGenres.isEmpty {
            suggestions.append(.init(id: Self.fantasyID, name: Self.fantasyName, symbol: "sparkles",
                                     source: .genres(fantasyGenres), isExample: true))
        }
        if hasEpisodes {
            suggestions.append(.init(id: Self.seriesID, name: "Сериал за сериалом", symbol: "tv.fill",
                                     source: .episodes, order: .seriesOrder, isExample: true))
        }
        let clips = videos.values.filter { $0.item.type == .video }.map(\.item.id).sorted()
        if suggestions.isEmpty && !clips.isEmpty {
            suggestions.append(.init(id: "example.videos", name: "Видео из библиотеки", symbol: "play.rectangle.fill",
                                     source: .lineup(clips), isExample: true))
        }
        themes = suggestions
    }

    static let ownerChannels: [LibraryChannel] = ownerMovieRules.sorted { $0.number < $1.number }.map { rule in
        .init(id: "builtin." + rule.number, name: rule.name, symbol: rule.symbol,
              source: .automatic(rule.number), order: .guideOrder, sourceNumber: rule.number)
    }

    static let baseChannels = ownerChannels + themeMovieRules.map { rule in
        LibraryChannel(id: "builtin." + rule.number, name: rule.name, symbol: rule.symbol,
                       source: .automatic(rule.number), sourceNumber: rule.number)
    }

    static let hitsNumber = "10"

    static func etvNumber(for channel: LibraryChannel) -> String? {
        if case let .automatic(number) = channel.source { return number }
        // Retain the identity and artwork of presets imported before built-in channels existed.
        guard channel.sourceChannelID != nil, channel.order == .guideOrder, channel.week == nil,
              case .lineup = channel.source, let number = channel.sourceNumber,
              ownerChannels.contains(where: { $0.sourceNumber == number }) else { return nil }
        return number
    }

    static func sharedSchedules(_ guide: ETVGuide, clockOffset: TimeInterval, items: [String: JellyfinItem],
                                pending: Set<String> = []) -> [String: LibraryChannelSchedule] {
        func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000 + clockOffset) }
        let unavailable = JellyfinItem(id: LibraryChannelProgram.unavailableID, name: "Передача недоступна", type: .unknown)
        var schedules: [String: LibraryChannelSchedule] = [:]
        for channel in guide.channels {
            var programs: [LibraryChannelProgram] = []
            for slot in channel.programs {
                let id = slot.itemId.map(ETVGuide.key)
                // While fetching later titles, show the uninterrupted part already resolved.
                if let id, pending.contains(id) { break }
                let item = id.flatMap { items[$0] } ?? unavailable
                programs.append(.init(item: item, start: date(slot.startMs), end: date(slot.endMs)))
            }
            if !programs.isEmpty { schedules[channel.number] = .init(broadcasts: programs) }
        }
        return schedules
    }

    func broadcastItem(id: String) -> JellyfinItem? { videos[id]?.item }

    static func automaticGenre(for number: String) -> String? {
        guard let rule = baseRules.first(where: { $0.number == number }), !rule.genres.isEmpty else { return nil }
        return russianGenreName(rule.name)
    }

    func automaticNumber(for channel: LibraryChannel) -> String? {
        if case .automatic(let number) = channel.source { return number }
        // An older installation may have imported an empty programme before its films were known.
        // Keep its saved definition, position and logo and provide a library-based programme.
        if channel.sourceChannelID != nil, channel.order == .guideOrder, channel.suggestedItemIDs != nil,
           let number = channel.sourceNumber, Self.ownerChannels.contains(where: { $0.sourceNumber == number }),
           case .lineup(let ids) = channel.source, ids.isEmpty {
            return number
        }
        return nil
    }

    func automaticLineups(channels: [LibraryChannel]) -> [String: [String]] {
        var lineups = stockMovieLists(channels: channels)
        if let episodeChannelNumber = OwnerChannelImport.episodeChannelNumber {
            for channel in channels where automaticNumber(for: channel) == episodeChannelNumber {
                lineups[channel.id] = archivedLineups[episodeChannelNumber] ?? []
            }
        }
        return lineups
    }

    /// Reserve existing numbered programmes, then fill the base genres together. Giving each
    /// genre a turn keeps a small library from being exhausted by the first broad channel.
    func stockMovieLists(channels: [LibraryChannel]) -> [String: [String]] {
        let movies = videos.values.lazy.map(\.item).filter { $0.type == .movie }
        let identities = Self.movieIdentities(movies)
        var uses: [String: Int] = [:]
        var automatic: [(id: String, number: String)] = []
        for channel in channels {
            if let number = automaticNumber(for: channel) {
                automatic.append((channel.id, number))
            } else if channel.sourceChannelID != nil || channel.sourceNumber != nil {
                for identity in Set(matches(channel.source).compactMap { identities[$0.item.id] }) {
                    uses[identity, default: 0] += 1
                }
            }
        }
        var result: [String: [String]] = [:]
        let ratedMovies = movies.filter { ($0.communityRating ?? 0) > 6 }
        let choices = automatic.compactMap { channel -> MovieChoices? in
            guard let rule = Self.baseRules.first(where: { $0.number == channel.number }) else { return nil }
            let original = archivedLineups[rule.number] ?? []
            let observed = Set(original)
            let reference = Set((rule.reference + (OwnerChannelImport.recommendations[rule.number] ?? [])).map(Self.normalized))
            let films = ratedMovies.compactMap { movie -> (item: JellyfinItem, isReference: Bool)? in
                let named = reference.contains(Self.normalized(movie.name)) ||
                    movie.originalTitle.map { reference.contains(Self.normalized($0)) } == true
                guard observed.contains(movie.id) || rule.accepts(movie, reference: named) else { return nil }
                return (movie, named)
            }
            let ranked = films.sorted { lhs, rhs in
                (lhs.isReference ? 0 : 1, -(lhs.item.communityRating ?? 0), lhs.item.id) <
                    (rhs.isReference ? 0 : 1, -(rhs.item.communityRating ?? 0), rhs.item.id)
            }
            let candidates = rule.number == Self.nostalgiaNumber
                ? Self.interleaveDecades(ranked.map(\.item)) : ranked.map(\.item.id)
            return MovieChoices(id: channel.id, number: channel.number, candidates: candidates,
                                preferred: Set(ranked.filter(\.isReference).map(\.item.id)), original: original)
        }.sorted { lhs, rhs in
            // The unrestricted hits channel can use films unused by the narrower themes.
            (lhs.number == Self.hitsNumber ? 1 : 0, lhs.candidates.count, lhs.id) <
                (rhs.number == Self.hitsNumber ? 1 : 0, rhs.candidates.count, rhs.id)
        }
        var chosen: [String: Set<String>] = [:]
        func pick(_ id: String, identity: String, for channelID: String) {
            uses[identity, default: 0] += 1
            result[channelID, default: []].append(id)
            chosen[channelID, default: []].insert(identity)
        }
        // Give the owner's observed picks first claim on both slots. Keep repeats in the original
        // sequence without counting them as additional channels.
        let ratedIDs = Set(ratedMovies.map(\.id))
        for choice in choices {
            result[choice.id] = []
            for id in choice.original {
                guard ratedIDs.contains(id), let identity = identities[id],
                      uses[identity, default: 0] < 2, chosen[choice.id]?.contains(identity) != true else { continue }
                pick(id, identity: identity, for: choice.id)
            }
        }
        for _ in 0..<32 {
            for choice in choices {
                let present = chosen[choice.id, default: []]
                guard present.count < 32 else { continue }
                let available = choice.candidates.lazy.compactMap { id -> (id: String, identity: String)? in
                    guard let identity = identities[id], !present.contains(identity),
                          uses[identity, default: 0] < 2 else { return nil }
                    return (id, identity)
                }
                let next = available.first { choice.preferred.contains($0.id) } ??
                    available.first { uses[$0.identity, default: 0] == 0 } ?? available.first
                guard let next else { continue }
                pick(next.id, identity: next.identity, for: choice.id)
            }
        }
        for choice in choices where !choice.original.isEmpty {
            let selected = result[choice.id, default: []]
            let selectedIDs = Set(selected)
            let original = Set(choice.original)
            result[choice.id] = choice.original.filter(selectedIDs.contains) + selected.filter { !original.contains($0) }
        }

        let presets = channels.filter(\.isExample).sorted { $0.id < $1.id }
        for channel in presets {
            switch channel.source {
            case .movies, .genres: break
            default: continue
            }
            let candidates = matches(channel.source).compactMap { video -> (item: JellyfinItem, identity: String)? in
                let item = video.item
                guard let identity = identities[item.id], uses[identity, default: 0] < 2,
                      usesUnratedExamples || (item.communityRating ?? 0) > 6 else { return nil }
                return (item, identity)
            }
            let ranked = candidates.sorted { lhs, rhs in
                (uses[lhs.identity, default: 0], -(lhs.item.communityRating ?? 0), lhs.item.id) <
                    (uses[rhs.identity, default: 0], -(rhs.item.communityRating ?? 0), rhs.item.id)
            }
            var selected = Set<String>()
            var ids: [String] = []
            for entry in ranked where selected.insert(entry.identity).inserted {
                ids.append(entry.item.id)
                uses[entry.identity, default: 0] += 1
                if ids.count == 24 { break }
            }
            result[channel.id] = ids
        }
        return result
    }

    private struct MovieChoices {
        let id: String
        let number: String
        let candidates: [String]
        let preferred: Set<String>
        let original: [String]
    }

    private static func interleaveDecades(_ items: [JellyfinItem]) -> [String] {
        let byDecade = Dictionary(grouping: items) { ($0.productionYear ?? 0) / 10 }
        let decades = (197...200).compactMap { byDecade[$0] }
        let rounds = decades.map(\.count).max() ?? 0
        return (0..<rounds).flatMap { offset in
            decades.compactMap { offset < $0.count ? $0[offset].id : nil }
        }
    }

    /// Alternate copies carry different Jellyfin item IDs. Provider identity links editions with
    /// different display names, while year and original title link copies with missing metadata IDs.
    private static func movieIdentities(_ movies: some Sequence<JellyfinItem>) -> [String: String] {
        func titleKey(_ movie: JellyfinItem) -> String? {
            let name = normalized(movie.originalTitle ?? movie.name)
            guard !name.isEmpty, let year = movie.productionYear else { return nil }
            return "title:\(year):\(name)"
        }
        let records = movies.map { (id: $0.id, provider: HomeMerger.dedupeKey($0), title: titleKey($0)) }
        var known: [String: Set<String>] = [:]
        for record in records {
            if let title = record.title, let provider = record.provider { known[title, default: []].insert(provider) }
        }
        return Dictionary(uniqueKeysWithValues: records.map { record in
            let titleProviders = record.title.flatMap { known[$0] }
            let fallback = titleProviders?.count == 1 ? titleProviders?.first : record.title
            return (record.id, record.provider ?? fallback ?? "item:" + record.id)
        })
    }

    private struct BaseMovieRule {
        let number: String
        let name: String
        let symbol: String
        var genres: Set<String> = []
        var reference: [String] = []

        func accepts(_ item: JellyfinItem, reference: Bool) -> Bool {
            switch number {
            case LibraryChannelCatalog.hitsNumber:
                return true
            case "31":
                let explicit = Set(["christmas", "christmas movie", "holiday film", "new year", "рождество",
                                    "рождественский фильм", "новый год", "новогодний фильм"])
                return reference || !(item.tags ?? []).lazy.map(LibraryChannelCatalog.normalized)
                    .allSatisfy { !explicit.contains($0) }
            case "91":
                let locations = Set(["soviet union", "ussr", "u.s.s.r.", "ссср", "советский союз"])
                return (item.productionYear ?? .max) <= 1991 &&
                    (reference || (item.productionLocations ?? []).contains { locations.contains(LibraryChannelCatalog.normalized($0)) })
            case LibraryChannelCatalog.nostalgiaNumber:
                guard let year = item.productionYear, (1970...2009).contains(year) else { return false }
                return reference || LibraryChannelCatalog.hasTag(item, in: ["cult classic", "cult film", "cult movie"])
            case "202":
                return LibraryChannelCatalog.hasTag(item, in: [
                    "based on true story", "based on a true story", "based on real events", "based on actual events",
                    "based on true events", "true story", "основано на реальных событиях", "на реальных событиях",
                    "основано на реальной истории", "реальная история"
                ])
            case "203":
                return LibraryChannelCatalog.hasTag(item, in: [
                    "based on comic", "based on comics", "based on comic book", "based on a comic book",
                    "based on graphic novel", "based on a graphic novel", "по комиксу", "по комиксам",
                    "на основе комикса", "экранизация комикса", "по графическому роману"
                ])
            default:
                return (item.genres ?? []).contains { genres.contains(LibraryChannelCatalog.normalized($0)) }
            }
        }
    }

    private static func hasTag(_ item: JellyfinItem, in tags: Set<String>) -> Bool {
        (item.tags ?? []).contains { tags.contains(normalized($0)) }
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "ё", with: "е")
    }

    private static let nostalgiaNumber = "201"
    private static let baseRules = ownerMovieRules + themeMovieRules

    private static let ownerMovieRules: [BaseMovieRule] = []

    private static let themeMovieRules: [BaseMovieRule] = [
        .init(number: nostalgiaNumber, name: "Ностальгия", symbol: "clock.arrow.circlepath"),
        .init(number: "202", name: "Реальные истории", symbol: "book.closed.fill"),
        .init(number: "203", name: "Комиксы", symbol: "burst.fill")
    ]

    private static let fantasyGenres: Set<String> = [
        "sci-fi", "science fiction", "sci-fi & fantasy", "adventure", "action & adventure", "фантастика", "приключения", "фэнтези"
    ]
}
