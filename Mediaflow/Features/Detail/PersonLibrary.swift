import Foundation

nonisolated enum PersonPortrait: Hashable, Sendable {
    case jellyfin(id: String, tag: String)
    case tmdb(path: String)

    init?(jellyfinID: String, tag: String?) {
        guard let tag, !tag.isEmpty else { return nil }
        self = .jellyfin(id: jellyfinID, tag: tag)
    }

    init?(tmdbPath: String?) {
        guard let tmdbPath, !tmdbPath.isEmpty else { return nil }
        self = .tmdb(path: tmdbPath)
    }
}

nonisolated struct LibraryPerson: Codable, Hashable, Sendable {
    let id: String
    let name: String
    let originalName: String?
    let birthDate: String?
    let providers: [String: String]?
    let imageTag: String?

    init(id: String, name: String, originalName: String?, birthDate: String?,
         providers: [String: String]?, imageTag: String?) {
        self.id = id
        self.name = name
        self.originalName = originalName
        self.birthDate = birthDate
        self.providers = providers
        self.imageTag = imageTag
    }

    init(_ item: JellyfinItem) {
        self.init(id: item.id, name: item.name, originalName: item.originalTitle,
                  birthDate: item.premiereDate.map { String($0.prefix(10)) },
                  providers: item.providerIds, imageTag: item.imageTags?.primary)
    }

    var names: [String] { [name] + (originalName.map { [$0] } ?? []) }
    var identity: PersonProviderIDs { PersonProviderIDs(providers) }
    var portrait: PersonPortrait? { PersonPortrait(jellyfinID: id, tag: imageTag) }
}

nonisolated struct PersonProviderIDs: Hashable, Sendable {
    private let values: [String: String]

    init(_ providers: [String: String]?) {
        var ids: [String: String] = [:]
        for (provider, id) in (providers ?? [:]).sorted(by: { $0.key < $1.key }) {
            let key = provider.lowercased()
            let value = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch key {
            case "tmdb":
                if let number = Int(value), number > 0 { ids[key] = String(number) }
            case "imdb":
                if value.hasPrefix("nm"), let number = Int(value.dropFirst(2)), number > 0 {
                    ids[key] = String(number)
                }
            default: break
            }
        }
        values = ids
    }

    init(tmdbID: Int?, imdbID: String? = nil) {
        self.init(["Tmdb": tmdbID.map(String.init) ?? "", "Imdb": imdbID ?? ""])
    }

    var tmdbID: Int? { values["tmdb"].flatMap(Int.init) }
    var imdbID: String? { values["imdb"] }
    var keys: Set<String> { Set(values.map { "\($0.key):\($0.value)" }) }

    func conflicts(with other: Self) -> Bool {
        values.contains { key, value in other.values[key].map { $0 != value } == true }
    }

    func identifies(_ other: Self) -> Bool {
        !conflicts(with: other) && !keys.isDisjoint(with: other.keys)
    }
}

nonisolated enum PersonName {
    static var usesRussian: Bool {
        let language = Bundle.main.preferredLocalizations.first ?? ""
        return Locale(identifier: language).language.languageCode?.identifier == "ru"
    }

    static func isRussian(_ name: String) -> Bool {
        name.range(of: #"\p{Cyrillic}"#, options: .regularExpression) != nil
            && name.range(of: #"\p{Latin}"#, options: .regularExpression) == nil
    }

    static func russianSpelling(in names: [String]) -> String? {
        names.first(where: isRussian)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func key(_ name: String) -> String {
        PersonLibrary.normalized(name)
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    static func romanKey(_ name: String) -> String {
        key(isRussian(name) ? (name.applyingTransform(.toLatin, reverse: false) ?? name) : name)
    }

    static func namesMatch(_ lhs: [String], _ rhs: [String]) -> Bool {
        lhs.contains { left in rhs.contains { namesMatch(left, $0) } }
    }

    static func matchesPublishedNames(_ names: [String], _ published: [String]) -> Bool {
        if namesMatch(names, published) { return true }
        // The catalog can list a full legal name where the library omits middle names.
        return names.contains { name in
            let words = key(name).split(separator: " ")
            guard words.count == 2 else { return false }
            return published.contains { alias in
                let full = key(alias).split(separator: " ")
                return full.count > 2 && full.first == words.first && full.last == words.last
            }
        }
    }

    private static func namesMatch(_ lhs: String, _ rhs: String) -> Bool {
        let left = romanKey(lhs)
        let right = romanKey(rhs)
        guard !left.isEmpty, !right.isEmpty else { return false }
        if left == right { return true }

        // Compare a localized spelling token by token. Phonetics are used only across scripts.
        guard isRussian(lhs) != isRussian(rhs),
              (isRussian(lhs) ? rhs : lhs).range(of: #"\p{Latin}"#, options: .regularExpression) != nil else {
            return false
        }
        let leftWords = left.split(separator: " ")
        let rightWords = right.split(separator: " ")
        guard leftWords.count >= 2, leftWords.count == rightWords.count else { return false }
        return zip(leftWords, rightWords).allSatisfy { first, second in
            if first == second { return true }
            guard first.count >= 3, second.count >= 3 else { return false }
            let phonetics = soundex(first)
            return phonetics.count > 1 && phonetics == soundex(second)
        }
    }

    /// Full Soundex consonant groups, retaining the entire token for name comparisons.
    private static func soundex(_ word: Substring) -> String {
        var result = ""
        var previous: Character?
        for letter in word {
            let code: Character
            switch letter {
            case "b", "f", "p", "v": code = "1"
            case "c", "g", "j", "k", "q", "s", "x", "z": code = "2"
            case "d", "t": code = "3"
            case "l": code = "4"
            case "m", "n": code = "5"
            case "r": code = "6"
            case "a", "e", "i", "o", "u", "y":
                if result.isEmpty { result.append("0") }
                previous = nil
                continue
            case "h", "w": continue
            default: return ""
            }
            if code != previous { result.append(code) }
            previous = code
        }
        return result
    }

    static func display(_ names: [String], russian: Bool = usesRussian) -> String {
        let choices = names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard let first = choices.first else { return "" }
        guard russian else { return choices.first { !isRussian($0) } ?? first }
        return choices.first(where: isRussian)
            ?? first.applyingTransform(.latinToCyrillic, reverse: false)
            ?? first
    }
}

/// A library's people identities only. Credits and user data are fetched live when the page opens.
nonisolated struct PersonDirectory: Sendable {
    nonisolated struct Snapshot: Codable, Sendable {
        let fetchedAt: Date
        let people: [LibraryPerson]
    }

    let snapshot: Snapshot
    let byID: [String: LibraryPerson]
    private let byProvider: [String: [LibraryPerson]]
    private let byName: [String: [LibraryPerson]]
    private let orderedNames: [String]

    init(_ snapshot: Snapshot) {
        self.snapshot = snapshot
        byID = Dictionary(snapshot.people.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var providers: [String: [LibraryPerson]] = [:]
        var names: [String: [LibraryPerson]] = [:]
        for person in snapshot.people {
            for key in person.identity.keys { providers[key, default: []].append(person) }
            for name in person.names { names[PersonName.key(name), default: []].append(person) }
        }
        byProvider = providers
        byName = names
        orderedNames = names.keys.sorted()
    }

    var isFresh: Bool { Date.now.timeIntervalSince(snapshot.fetchedAt) < 24 * 60 * 60 }

    func candidates(ids: PersonProviderIDs, names: [String]) -> [LibraryPerson] {
        let providers = ids.keys.sorted().flatMap { byProvider[$0] ?? [] }
        // A catalog route can start with just a TMDB ID. A direct match can supply the IMDb
        // ID needed to find a second library record with a conflicting TMDB ID.
        let imdbIDs = Set(providers.filter { $0.identity.identifies(ids) }.compactMap(\.identity.imdbID))
        let linked = imdbIDs.sorted().flatMap { byProvider["imdb:\($0)"] ?? [] }
        let named = names.flatMap { byName[PersonName.key($0)] ?? [] }
        return PersonLibrary.uniquePeople(providers + linked + named)
    }

    func search(_ term: String, limit: Int) -> [LibraryPerson] {
        let query = PersonName.key(term)
        guard !query.isEmpty, limit > 0 else { return [] }
        var matches = Array(PersonLibrary.uniquePeople(byName[query] ?? []).prefix(limit))
        if matches.count == limit { return matches }
        var seen = Set(matches.map(\.id))
        for key in orderedNames where key != query && key.contains(query) {
            for person in byName[key] ?? [] where seen.insert(person.id).inserted {
                matches.append(person)
                if matches.count == limit { return matches }
            }
        }
        return matches
    }

    @concurrent static func prepare(_ snapshot: Snapshot) async -> Self { Self(snapshot) }
}

nonisolated struct PersonSearchHit: Identifiable, Sendable {
    let people: [LibraryPerson]
    var catalog: SeerrPersonSearchResult?
    private let russian: Bool

    init(people: [LibraryPerson], catalog: SeerrPersonSearchResult? = nil, russian: Bool) {
        self.people = people
        self.catalog = catalog
        self.russian = russian
    }

    var person: LibraryPerson? { PersonLibrary.preferred(people, russian: russian) }
    var photo: LibraryPerson? {
        if let person, person.portrait != nil { return person }
        return people.first { $0.portrait != nil }
    }
    var portrait: PersonPortrait? { photo?.portrait ?? PersonPortrait(tmdbPath: catalog?.profilePath) }
    var tmdbID: Int? { catalog?.id ?? PersonLibrary.unambiguousTMDBID(people) }
    var id: String { person.map { "jellyfin-\($0.id)" } ?? "tmdb-\(tmdbID ?? 0)" }
    private var names: [String] { (person?.names ?? []) + people.flatMap(\.names) + (catalog.map { [$0.name] } ?? []) }
    var name: String { PersonName.display(names, russian: russian) }
    var confirmedName: String? { russian ? PersonName.russianSpelling(in: names) : nil }

    static func merge(local: [LibraryPerson], catalog: [SeerrPersonSearchResult], directory: PersonDirectory?,
                      russian: Bool = PersonName.usesRussian) -> [Self] {
        let people = PersonLibrary.uniquePeople(local)
        var covered = Set<String>()
        var hits: [Self] = []
        for person in people where !covered.contains(person.id) {
            let candidates = people + (directory?.candidates(ids: person.identity, names: person.names) ?? [])
            let matches = PersonLibrary.aliases(of: person, in: candidates, catalogID: person.identity,
                                               names: person.originalName.map { [$0] } ?? [])
            covered.formUnion(matches.map(\.id))
            hits.append(Self(people: matches, russian: russian))
        }

        var catalogIDs = Set<Int>()
        for person in catalog where catalogIDs.insert(person.id).inserted {
            let identified = hits.firstIndex { PersonLibrary.unambiguousTMDBID($0.people) == person.id }
                ?? hits.firstIndex { hit in hit.people.contains { $0.identity.tmdbID == person.id } }
            if let index = identified {
                if case nil = hits[index].catalog { hits[index].catalog = person }
                continue
            }
            let target = PersonName.key(person.name)
            let named = hits.indices.filter { index in
                let hit = hits[index]
                return hit.people.contains { $0.names.map(PersonName.key).contains(target) }
            }
            if named.count == 1, let index = named.first, case nil = hits[index].catalog,
               hits[index].people.allSatisfy({ $0.identity.tmdbID == nil }),
               catalog.filter({ PersonName.key($0.name) == target }).count == 1 {
                hits[index].catalog = person
                continue
            }
            let provider = PersonProviderIDs(tmdbID: person.id)
            let candidates = directory?.candidates(ids: provider, names: []) ?? []
            let matches = PersonLibrary.aliases(of: nil, in: candidates, catalogID: provider, names: [])
            hits.append(Self(people: matches, catalog: person, russian: russian))
        }
        return hits
    }
}

/// A person's titles and episode appearances in the Jellyfin library.
struct PersonLibraryResults: Equatable, Sendable {
    var movies: [JellyfinItem] = []
    var series: [JellyfinItem] = []
    var episodes: [JellyfinItem] = []

    var isEmpty: Bool { movies.isEmpty && series.isEmpty && episodes.isEmpty }

    static let empty = PersonLibraryResults()
}

/// Resolving a person page onto the local library. Kept out of the view so the matching rules,
/// which are the part that can silently pick the wrong person, are testable on their own.
enum PersonLibrary {
    static let pageSize = 60
    /// Name searches are narrow already; this only has to survive a handful of same-named people.
    static let personCandidateLimit = 12

    /// Which library person a page belongs to. The name search only narrows the field, the TMDB id
    /// decides, the same split `findByProviderIDs` uses for titles.
    ///
    /// A candidate carrying a *different* TMDB id is a different person, not a weak match, so it is
    /// out. People the server never identified stay eligible, since Jellyfin libraries routinely
    /// carry cast with no provider ids at all, but only while the name is unambiguous: two
    /// unidentified people of the same name cannot be told apart, and guessing would attach a
    /// stranger's filmography to the page.
    static func matchPerson(in candidates: [JellyfinItem], name: String, tmdbID: Int?) -> JellyfinItem? {
        // The id outranks the name: "Robert Downey Jr." and "Robert Downey, Jr." are the same person,
        // and a proven id must not lose to a punctuation difference.
        if let tmdbID, let identified = candidates.first(where: { $0.carriesProviderID("tmdb.\(tmdbID)") }) {
            return identified
        }

        let target = normalized(name)
        guard !target.isEmpty else { return nil }
        let named = candidates.filter { normalized($0.name) == target }
        guard tmdbID != nil else { return named.count == 1 ? named.first : nil }

        let unidentified = named.filter { $0.tmdbID == nil }
        return unidentified.count == 1 ? unidentified.first : nil
    }

    /// Jellyfin person id for the page. Cast taps inside the app already know it; a page reached
    /// from Seerr (catalog cast, the people row in search) knows only the TMDB id and pays one
    /// name search for it.
    static func resolvePersonID(
        itemService: JellyfinItemServiceProtocol,
        userID: String,
        jellyfinPersonID: String?,
        name: String,
        tmdbID: Int?
    ) async -> String? {
        if let jellyfinPersonID, !jellyfinPersonID.isEmpty { return jellyfinPersonID }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let candidates = try? await itemService.searchPersons(
            userID: userID, name: trimmed, limit: personCandidateLimit
        ) else { return nil }
        return matchPerson(in: candidates, name: trimmed, tmdbID: tmdbID)?.id
    }

    /// Fetch each type independently so a failing query leaves the other results usable.
    static func load(
        itemService: JellyfinItemServiceProtocol,
        userID: String,
        personID: String
    ) async -> PersonLibraryResults {
        await load(itemService: itemService, userID: userID, personIDs: [personID])
    }

    static func load(
        itemService: JellyfinItemServiceProtocol,
        userID: String,
        personIDs: [String],
        onFirstPage: (@MainActor (ItemType, [JellyfinItem]) -> Void)? = nil
    ) async -> PersonLibraryResults {
        let ids = Set(personIDs.filter { !$0.isEmpty }).sorted()
        guard !ids.isEmpty else { return .empty }
        async let movies = items(
            itemService: itemService, userID: userID, personIDs: ids,
            type: .movie, sortBy: "PremiereDate,SortName", sortOrder: "Descending", onFirstPage: onFirstPage
        )
        async let series = items(
            itemService: itemService, userID: userID, personIDs: ids,
            type: .series, sortBy: "PremiereDate,SortName", sortOrder: "Descending", onFirstPage: onFirstPage
        )
        // Guest spots scatter across shows, so episodes read best grouped by series and in order.
        async let episodes = items(
            itemService: itemService, userID: userID, personIDs: ids,
            type: .episode, sortBy: "SeriesSortName,ParentIndexNumber,IndexNumber", sortOrder: "Ascending"
        )
        let (films, shows, appearances) = await (movies, series, episodes)
        // An episode-only credit must keep its own route. Some metadata providers also
        // list guests on the series. Only replace that entry when a real episode exists.
        let parents = Set(appearances.compactMap(\.seriesId))
        let roles = Set(ids)
        let regularShows = shows.filter { show in
            !parents.contains(show.id) || !guestOnly(show, roles: roles)
        }
        let regularIDs = Set(regularShows.map(\.id))
        let guests = appearances.filter { episode in
            guard let seriesID = episode.seriesId else { return true }
            return !regularIDs.contains(seriesID)
        }
        return PersonLibraryResults(movies: films, series: regularShows, episodes: guests)
    }

    private static func guestOnly(_ show: JellyfinItem, roles: Set<String>) -> Bool {
        let credits = (show.people ?? []).filter { roles.contains($0.id) }
        return !credits.isEmpty && credits.allSatisfy { $0.type?.lowercased() == "gueststar" }
    }

    private static func items(
        itemService: JellyfinItemServiceProtocol,
        userID: String,
        personIDs: [String],
        type: ItemType,
        sortBy: String,
        sortOrder: String,
        onFirstPage: (@MainActor (ItemType, [JellyfinItem]) -> Void)? = nil
    ) async -> [JellyfinItem] {
        var query = ItemQuery(
            includeItemTypes: [type],
            sortBy: sortBy,
            sortOrder: sortOrder,
            limit: pageSize,
            startIndex: 0,
            personIDs: personIDs,
            // Asked for on the wire so the row limit is spent on titles the library actually holds.
            isMissing: type == .episode ? false : nil,
            // Read credit types once per series, not the cast of every individual episode.
            fields: JellyfinEndpoint.homeRowFields + (type == .series ? ",People" : "")
        )
        var items: [JellyfinItem] = []
        var seen = Set<String>()
        while !Task.isCancelled,
              let response = try? await itemService.getCollectionItems(userID: userID, query: query) {
            let nextPage = response.items.filter { seen.insert($0.id).inserted }
            guard !nextPage.isEmpty else { break }
            if items.isEmpty, let onFirstPage, !Task.isCancelled {
                // Guest credits need the episode results before we can place them.
                let roles = Set(personIDs)
                let preview = presentable(nextPage).filter { type != .series || !guestOnly($0, roles: roles) }
                if !preview.isEmpty { onFirstPage(type, preview) }
            }
            items += nextPage
            let offset = (query.startIndex ?? 0) + response.items.count
            guard offset < response.totalRecordCount else { break }
            query.startIndex = offset
        }
        return presentable(items)
    }

    /// "In Your Library" has to mean it. A server with "display missing episodes" on lists episodes
    /// it holds no file for, and Jellyfin's `IsMissing` filter covers the missing ones but not the
    /// unaired ones, so the location decides here rather than the query (upstream #57).
    static func presentable(_ items: [JellyfinItem]) -> [JellyfinItem] {
        items.filter { !$0.isVirtual }
    }

    /// Shared with PersonTMDBMatch so a Jellyfin person and a TMDB one are compared by the same rule.
    nonisolated static func normalized(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
    }

    nonisolated static func uniquePeople(_ people: [LibraryPerson]) -> [LibraryPerson] {
        var seen = Set<String>()
        return people.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
    }

    nonisolated static func preferred(_ people: [LibraryPerson], russian: Bool = PersonName.usesRussian) -> LibraryPerson? {
        people.min { left, right in
            let leftMatches = PersonName.isRussian(left.name) == russian
            let rightMatches = PersonName.isRussian(right.name) == russian
            if leftMatches != rightMatches { return leftMatches }
            return (PersonName.key(left.name), left.id) < (PersonName.key(right.name), right.id)
        }
    }

    nonisolated static func unambiguousTMDBID(_ people: [LibraryPerson]) -> Int? {
        let ids = Set(people.compactMap(\.identity.tmdbID))
        return ids.count == 1 ? ids.first : nil
    }

    static func searchAliasNames(itemService: JellyfinItemServiceProtocol, userID: String,
                                 names: [String], excluding: [LibraryPerson]) async -> [LibraryPerson] {
        var known = Set(excluding.flatMap(\.names).map(PersonName.key))
        let terms = names.filter { name in
            let key = PersonName.key(name)
            return !key.isEmpty && known.insert(key).inserted
        }.prefix(4)
        return await withTaskGroup(of: [LibraryPerson].self) { group in
            for name in terms {
                let fetch: @MainActor @Sendable () async -> [LibraryPerson] = {
                    let items = (try? await itemService.searchPersons(userID: userID, name: name,
                                                                     limit: personCandidateLimit)) ?? []
                    return items.map(LibraryPerson.init)
                }
                group.addTask { await fetch() }
            }
            var matches: [LibraryPerson] = []
            for await people in group { matches += people }
            return matches
        }
    }

    /// Matching TMDB IDs identify records directly. IMDb IDs can carry a copied birth date,
    /// so a conflicting provider requires independent agreement in the names as well.
    nonisolated static func aliases(of seed: LibraryPerson?, in people: [LibraryPerson],
                                   catalogID: PersonProviderIDs, names: [String],
                                   birthDate: String? = nil) -> [LibraryPerson] {
        let candidates = uniquePeople(people)
        var matched = seed.map { [$0] } ?? []
        let knownNames = Set(names.map(PersonName.key)).subtracting([""])
        let knownDate = birthDate.map { String($0.prefix(10)) } ?? seed?.birthDate
        for candidate in candidates where candidate.id != seed?.id {
            let provider = candidate.identity
            guard !provider.conflicts(with: catalogID),
                  matched.allSatisfy({ !provider.conflicts(with: $0.identity) }) else { continue }
            if let tmdbID = provider.tmdbID,
               tmdbID == catalogID.tmdbID || matched.contains(where: { $0.identity.tmdbID == tmdbID }) {
                matched.append(candidate)
                continue
            }
            if let date = candidate.birthDate, let knownDate, date != knownDate { continue }
            let exact = candidate.names.map(PersonName.key).first { knownNames.contains($0) }
            if let exact, candidates.filter({ $0.names.map(PersonName.key).contains(exact) }).count == 1 {
                matched.append(candidate)
                continue
            }
            if let knownDate, knownDate == candidate.birthDate, let seed,
               PersonName.romanKey(seed.name) == PersonName.romanKey(candidate.name) {
                matched.append(candidate)
            }
        }

        let imdbIDs = Set(([catalogID] + matched.map(\.identity)).compactMap(\.imdbID))
        let localBirthdays = Set(matched.compactMap(\.birthDate))
        guard imdbIDs.count == 1, let imdbID = imdbIDs.first, localBirthdays.count <= 1 else { return matched }

        // Use the records already identified above. A tentative alias cannot validate another one.
        let anchors = matched
        let seen = Set(anchors.map(\.id))
        let aliases = candidates.filter { candidate in
            let provider = candidate.identity
            guard !seen.contains(candidate.id), provider.imdbID == imdbID else { return false }
            let agreesOnBirthDate: Bool
            if let localBirthday = localBirthdays.first, let birthday = candidate.birthDate {
                guard birthday == localBirthday else { return false }
                agreesOnBirthDate = true
            } else {
                agreesOnBirthDate = false
            }
            let providerConflict = provider.conflicts(with: catalogID) || anchors.contains {
                provider.conflicts(with: $0.identity)
            }
            if providerConflict && !agreesOnBirthDate { return false }
            let candidateName = PersonName.key(candidate.name)
            return anchors.contains { anchor in
                let anchorName = PersonName.key(anchor.name)
                // In a provider conflict, the same display name could belong to two namesakes.
                guard !providerConflict || anchorName != candidateName else { return false }
                return PersonName.namesMatch(anchor.names, candidate.names)
                    || (knownNames.contains(anchorName) && knownNames.contains(candidateName))
            }
        }
        return matched + aliases
    }
}
