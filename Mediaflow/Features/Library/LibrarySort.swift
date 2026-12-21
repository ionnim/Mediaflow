import Foundation

/// Sort key for the library grids (upstream #78). The raw value is the storage/wire form and must stay
/// stable; `jellyfinValue` is the server's `SortBy`, which is free to differ.
enum LibrarySortKey: String, CaseIterable, Sendable {
    case title
    case releaseDate
    case dateAdded
    case rating
    case runtime

    var jellyfinValue: String {
        switch self {
        case .title: "SortName"
        case .releaseDate: "PremiereDate"
        case .dateAdded: "DateCreated"
        case .rating: "CommunityRating"
        case .runtime: "Runtime"
        }
    }

    /// Direction a freshly picked key starts in: newest, best and longest first everywhere except the alphabet.
    var startsDescending: Bool { self != .title }

    var localizedLabel: String {
        switch self {
        case .title:
            String(localized: "library.sort.key.title", defaultValue: "Title")
        case .releaseDate:
            String(localized: "library.sort.key.releaseDate", defaultValue: "Release date")
        case .dateAdded:
            String(localized: "library.sort.key.dateAdded", defaultValue: "Date added")
        case .rating:
            String(localized: "library.sort.key.rating", defaultValue: "Rating")
        case .runtime:
            String(localized: "library.sort.key.runtime", defaultValue: "Runtime")
        }
    }

    /// Per-key wording, because "descending" reads as Z-A on titles, newest on dates and highest on
    /// ratings; the same two words for all five would leave the user guessing which end they get.
    func localizedDirection(descending: Bool) -> String {
        switch self {
        case .title:
            descending
                ? String(localized: "library.sort.direction.zToA", defaultValue: "Z to A")
                : String(localized: "library.sort.direction.aToZ", defaultValue: "A to Z")
        case .releaseDate, .dateAdded:
            descending
                ? String(localized: "library.sort.direction.newestFirst", defaultValue: "Newest first")
                : String(localized: "library.sort.direction.oldestFirst", defaultValue: "Oldest first")
        case .rating:
            descending
                ? String(localized: "library.sort.direction.highestFirst", defaultValue: "Highest first")
                : String(localized: "library.sort.direction.lowestFirst", defaultValue: "Lowest first")
        case .runtime:
            descending
                ? String(localized: "library.sort.direction.longestFirst", defaultValue: "Longest first")
                : String(localized: "library.sort.direction.shortestFirst", defaultValue: "Shortest first")
        }
    }
}

/// A library grid's sort choice: which key, in which direction.
struct LibrarySort: Equatable, Sendable {
    var key: LibrarySortKey
    var descending: Bool

    /// What every grid shipped with before upstream #78, and what an unset or unreadable stored value falls back to.
    static let `default` = LibrarySort(key: .title, descending: false)

    #if os(tvOS)
    static let newest = LibrarySort(key: .releaseDate, descending: true)

    /// The watch filter starts at All, so even a saved rating order does
    /// not match the “Best unwatched” shortcut on entry.
    func selectsMenuOnEntry(isCollection: Bool) -> Bool {
        self != .default && (isCollection || self != .newest)
    }
    #endif

    init(key: LibrarySortKey, descending: Bool) {
        self.key = key
        self.descending = descending
    }

    /// Tolerant read for UserDefaults and cloud payloads: a missing value is a fresh install, an
    /// unparsable one a key written by a newer build. Both keep the shipped default rather than
    /// failing the read.
    init(storedValue: String?) {
        guard let storedValue else { self = .default; return }
        let parts = storedValue.split(separator: ":", maxSplits: 1)
        guard let rawKey = parts.first, let key = LibrarySortKey(rawValue: String(rawKey)) else {
            self = .default
            return
        }
        self.key = key
        self.descending = parts.count > 1 ? parts[1] == "desc" : key.startsDescending
    }

    var storageValue: String {
        "\(key.rawValue):\(descending ? "desc" : "asc")"
    }

    /// `SortBy` with SortName appended as the tiebreaker. Half a library carries no premiere date, no
    /// rating or no runtime, and Jellyfin returns those ties in whatever order the query plan hands
    /// over; that order is not stable between requests, so a paginated grid would drop and duplicate
    /// items across page boundaries.
    var jellyfinSortBy: String {
        key == .title ? key.jellyfinValue : "\(key.jellyfinValue),SortName"
    }

    /// One value, not a per-field list: older servers apply a single order to every sort field, so the
    /// SortName tiebreaker runs Z-A under a descending primary. Deterministic either way, which is all
    /// the tiebreaker is there for.
    var jellyfinSortOrder: String {
        descending ? "Descending" : "Ascending"
    }

    /// Only the library's newest-release order excludes unaired titles. A collection
    /// may not have a premiere date at all and a narrower caller date must survive.
    func applied(to query: ItemQuery, libraryDate: Date? = nil) -> ItemQuery {
        var copy = query
        copy.sortBy = jellyfinSortBy
        copy.sortOrder = jellyfinSortOrder
        if let libraryDate, key == .releaseDate, descending, query.includeItemTypes != [.boxSet] {
            copy.maxPremiereDate = min(query.maxPremiereDate ?? libraryDate, libraryDate)
        }
        return copy
    }

    /// Tapping the active key flips its direction, tapping another adopts that key's natural one.
    func toggled(to key: LibrarySortKey) -> LibrarySort {
        key == self.key
            ? LibrarySort(key: key, descending: !descending)
            : LibrarySort(key: key, descending: key.startsDescending)
    }

    var localizedSummary: String {
        "\(key.localizedLabel) · \(key.localizedDirection(descending: descending))"
    }
}

/// Identifies which grid a stored sort belongs to: the profile scope it lives in plus a key that is
/// stable across settings the tile's `cacheKey` folds in (the collection-grouping mode changes that one).
struct LibrarySortScope: Hashable, Sendable {
    let scope: String
    let key: String

    static func library(id: String, scope: String) -> LibrarySortScope {
        LibrarySortScope(scope: scope, key: "library-\(id)")
    }

    static func genre(name: String, scope: String) -> LibrarySortScope {
        LibrarySortScope(scope: scope, key: "genre-\(name)")
    }

    static func homeRow(_ type: String, scope: String) -> LibrarySortScope {
        LibrarySortScope(scope: scope, key: "homeRow-\(type)")
    }
}

/// Per-profile, per-tile sort choice. Plain `UserDefaults` like `HomeRowConfig`'s other per-server
/// settings; the iCloud mirror rides along in `HomeRowsSyncState` (upstream #78).
///
/// The default is written out rather than removed. Collect publishes the whole map and apply is
/// last-writer-wins, so a removed key would read as "this scope was never touched" and let a stale
/// remote entry win a device's deliberate reset back to Title A-Z.
enum LibrarySortStore {
    private static func prefix(scope: String) -> String { "librarySort.\(scope)." }

    static func storageKey(_ scope: LibrarySortScope) -> String {
        prefix(scope: scope.scope) + scope.key
    }

    static func sort(_ scope: LibrarySortScope) -> LibrarySort {
        sort(scope, fallback: .default)
    }

    static func sort(_ scope: LibrarySortScope, fallback: LibrarySort) -> LibrarySort {
        guard let stored = UserDefaults.standard.string(forKey: storageKey(scope)) else { return fallback }
        return LibrarySort(storedValue: stored)
    }

    static func setSort(_ sort: LibrarySort, scope: LibrarySortScope) {
        UserDefaults.standard.set(sort.storageValue, forKey: storageKey(scope))
    }

    /// Every tile this profile scope has a choice for, keyed by scope key. Feeds `collectServerPayload`.
    static func allSorts(scope: String) -> [String: String] {
        let prefix = prefix(scope: scope)
        var result: [String: String] = [:]
        for (key, value) in UserDefaults.standard.dictionaryRepresentation() where key.hasPrefix(prefix) {
            guard let stored = value as? String else { continue }
            result[String(key.dropFirst(prefix.count))] = stored
        }
        return result
    }

    /// Writes a cloud payload's map back. Scopes the payload does not mention keep their local value:
    /// the sending device may simply never have opened that tile.
    static func applySorts(_ sorts: [String: String], scope: String) {
        for (scopeKey, stored) in sorts {
            UserDefaults.standard.set(
                stored, forKey: storageKey(LibrarySortScope(scope: scope, key: scopeKey))
            )
        }
    }
}

extension LibrarySort {
    struct Values {
        let name: String
        let releaseDate: String?
        let dateAdded: String?
        let rating: Double?
        let runtime: Int64?

        init(name: String, releaseDate: String? = nil, dateAdded: String? = nil,
             rating: Double? = nil, runtime: Int64? = nil) {
            self.name = name
            self.releaseDate = releaseDate
            self.dateAdded = dateAdded
            self.rating = rating
            self.runtime = runtime
        }

        init(_ item: JellyfinItem) {
            self.init(name: item.sortName ?? item.name, releaseDate: item.premiereDate, dateAdded: item.dateCreated,
                      rating: item.communityRating, runtime: item.runTimeTicks)
        }
    }

    /// The client-side order a merged grid needs, matching what the server returns for this sort:
    /// the key in the chosen direction, a missing value as the smallest, SortName as the
    /// tiebreaker. nil only for two items the order cannot tell apart.
    func orders(_ lhs: JellyfinItem, before rhs: JellyfinItem) -> Bool? {
        orders(Values(lhs), before: Values(rhs))
    }

    func orders(_ lhs: Values, before rhs: Values) -> Bool? {
        func compare<T: Comparable>(_ l: T?, _ r: T?) -> Bool? {
            switch (l, r) {
            case let (l?, r?): l == r ? nil : (descending ? l > r : l < r)
            // A missing value is the smallest, as SQLite (under Jellyfin) sorts NULL: first when
            // ascending, last when descending. Each server's stream arrives in that order, and a
            // merge that disagrees with it drains one server before the other.
            case (.some, .none): descending
            case (.none, .some): !descending
            case (.none, .none): nil
            }
        }
        let primary: Bool?
        switch key {
        case .title: primary = nil
        case .releaseDate: primary = compare(lhs.releaseDate, rhs.releaseDate)
        case .dateAdded: primary = compare(lhs.dateAdded, rhs.dateAdded)
        case .rating: primary = compare(lhs.rating, rhs.rating)
        case .runtime: primary = compare(lhs.runtime, rhs.runtime)
        }
        if let primary { return primary }
        let byName = lhs.name.localizedStandardCompare(rhs.name)
        guard byName != .orderedSame else { return nil }
        // Title sorts honour the direction; for the other keys SortName is a tiebreaker and runs in
        // the same direction, as the server's single SortOrder does.
        return descending ? byName == .orderedDescending : byName == .orderedAscending
    }
}

nonisolated enum RussianLibraryTitles {
    private static let locale = Locale(identifier: "ru_RU")
    private static let punctuation = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
    // Use the letters' actual alphabet positions, including Ё and Й, for comparisons within titles.
    private static let ranks = Dictionary(uniqueKeysWithValues:
        "абвгдеёжзийклмнопрстуфхцчшщъыьэюя".unicodeScalars.enumerated().map { offset, letter in
            (letter, UnicodeScalar(0xE000 + offset)!)
        }
    )

    static func sorted(_ items: [JellyfinItem], descending: Bool, keepsSectionOrder: Bool = false) -> [JellyfinItem] {
        items.map { item in
            let name = normalized(item.name)
            let first = name.unicodeScalars.first
            let group = first.map { ranks[$0] != nil ? 1 : ($0.properties.isAlphabetic ? 2 : 0) } ?? 0
            let order = String(String.UnicodeScalarView(name.unicodeScalars.map { ranks[$0] ?? $0 }))
            return (item: item, group: group, order: order)
        }.sorted { lhs, rhs in
            if lhs.group != rhs.group {
                // TV keeps #, Russian and Latin in place when reversing each section.
                if keepsSectionOrder { return lhs.group < rhs.group }
                return descending ? lhs.group > rhs.group : lhs.group < rhs.group
            }
            let comparison = lhs.order.compare(rhs.order, options: .numeric, locale: locale)
            return comparison == (descending ? .orderedDescending : .orderedAscending)
        }.map(\.item)
    }

    static func letter(for title: String) -> String {
        guard let first = normalized(title).unicodeScalars.first, first.properties.isAlphabetic else { return "#" }
        return String(first).uppercased(with: locale)
    }

    static func cacheScope(_ scope: FilterCacheScope?) -> FilterCacheScope? {
        #if os(tvOS)
        scope.map { FilterCacheScope(key: "tvIndexedTitles.v2.\($0.key)", identity: $0.identity) }
        #else
        scope.map { FilterCacheScope(key: "mobileRussianTitles.\($0.key)", identity: $0.identity) }
        #endif
    }

    private static func normalized(_ title: String) -> String {
        title.trimmingCharacters(in: punctuation).lowercased(with: locale).precomposedStringWithCanonicalMapping
    }
}

/// Visibility callbacks aren't ordered. Look up only the posters on screen and
/// restore their order without constructing every origin key on every scroll.
nonisolated struct LibraryTitleIndex: Sendable {
    let items: [JellyfinItem]
    private let positions: [String: Int]
    #if os(tvOS)
    let letters: [String]
    private let firstPositions: [String: Int]

    func firstPosition(for letter: String) -> Int? { firstPositions[letter] }
    #endif

    init(_ candidates: [JellyfinItem], descending: Bool) {
        #if os(tvOS)
        items = RussianLibraryTitles.sorted(candidates, descending: descending, keepsSectionOrder: true)
        var first: [String: Int] = [:]
        var orderedLetters: [String] = []
        #else
        items = RussianLibraryTitles.sorted(candidates, descending: descending)
        #endif
        var index = [String: Int](minimumCapacity: items.count)
        for (position, item) in items.enumerated() {
            index[item.originKey] = position
            #if os(tvOS)
            let letter = RussianLibraryTitles.letter(for: item.name)
            if first[letter] == nil {
                first[letter] = position
                orderedLetters.append(letter)
            }
            #endif
        }
        positions = index
        #if os(tvOS)
        firstPositions = first
        letters = orderedLetters
        #endif
    }

    func item(withKey key: String) -> JellyfinItem? { positions[key].map { items[$0] } }

    func visible(_ ids: Set<String>) -> [JellyfinItem] {
        ids.compactMap { positions[$0] }.sorted().map { items[$0] }
    }
}

/// Keeps the first page of a few recent alphabetically ordered results in the open grid.
struct LibraryTitleResultsCache {
    struct Key: Equatable {
        struct Source: Equatable {
            let identity: CacheIdentity
            let queryItems: [URLQueryItem]?
            var genreTagFilter: GenreTagFilter? = nil
        }

        let scope: FilterCacheScope
        let sources: [Source]
        let hidesAudioPlaylists: Bool
    }

    struct Result {
        let items: [JellyfinItem]
        let isComplete: Bool
    }

    private static let capacity = 4
    private var entries: [(key: Key, result: Result)] = []
    private(set) var revision = 0

    subscript(key: Key) -> Result? {
        entries.first { $0.key == key }?.result
    }

    mutating func store(_ items: [JellyfinItem], for key: Key, limit: Int) {
        let limit = max(1, limit)
        let result = Result(items: Array(items.prefix(limit)), isComplete: items.count <= limit)
        entries.removeAll { $0.key == key }
        if entries.count == Self.capacity { entries.removeFirst() }
        entries.append((key, result))
    }

    mutating func invalidate() {
        entries.removeAll()
        revision &+= 1
    }
}
