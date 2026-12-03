import Foundation

nonisolated enum GenreFilter {
    enum TaggedGenre: String, CaseIterable, Codable, Hashable, Sendable {
        case anime, martialArts, musical, talkShow

        var englishName: String {
            switch self {
            case .anime: "Anime"
            case .martialArts: "Martial Arts"
            case .musical: "Musical"
            case .talkShow: "Talk Show"
            }
        }

        var russianName: String {
            switch self {
            case .anime: "Аниме"
            case .martialArts: "Боевые искусства"
            case .musical: "Мюзикл"
            case .talkShow: "Ток-шоу"
            }
        }

        var names: [String] {
            let canonical = [englishName, russianName]
            switch self {
            case .anime: return canonical
            case .martialArts: return canonical + ["Martial Art", "Мартиал Артс", "Единоборства"]
            case .musical: return canonical + ["Musicals", "Мюзиклы"]
            case .talkShow: return canonical + ["Talk", "Talk Shows", "Talk-Show", "Ток шоу"]
            }
        }

        var tagNames: [String] {
            switch self {
            case .martialArts: ["martial arts", "martial art", "боевые искусства"]
            case .talkShow: ["talk show", "talk shows", "talk-show", "ток-шоу", "ток шоу"]
            case .anime, .musical: names.map { $0.lowercased() }
            }
        }

        func matches(_ value: String) -> Bool {
            let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return names.contains { $0.caseInsensitiveCompare(value) == .orderedSame }
        }

        func hasTag(in tags: [String]?) -> Bool {
            let names = Set(tagNames)
            return tags?.contains { names.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) } == true
        }
    }

    static var usesRussian: Bool {
        isRussian(Bundle.main.preferredLocalizations.first ?? "")
    }

    static func isRussian(_ language: String) -> Bool {
        Locale(identifier: language).language.languageCode?.identifier == "ru"
    }

    static let primary: Set<String> = [
        "Action",
        "Adventure",
        "Animation",
        animeEnglish,
        "Comedy",
        "Crime",
        "Documentary",
        "Drama",
        "Family",
        "Fantasy",
        "History",
        "Horror",
        "Music",
        "Mystery",
        "Romance",
        "Science Fiction",
        "Thriller",
        "War",
        "Western",
    ]

    static let animeEnglish = TaggedGenre.anime.englishName
    static let animeRussian = TaggedGenre.anime.russianName
    private static let animationRussian = "Мультфильм"
    private static let hiddenNames = Set(["Suspense", "Суспенсе", "Суспенс", "Саспенс"].map(key))

    static func isHidden(_ name: String) -> Bool { hiddenNames.contains(key(name)) }

    static func hasAnimeTag(_ tags: [String]?) -> Bool {
        TaggedGenre.anime.hasTag(in: tags)
    }

    static func taggedGenres(in tags: [String]) -> Set<TaggedGenre> {
        Set(TaggedGenre.allCases.filter { $0.hasTag(in: tags) })
    }

    static func isAnimation(_ name: String) -> Bool {
        russianNames[key(name)] == animationRussian
    }

    static func isAction(_ name: String) -> Bool { russianNames[key(name)] == "Боевик" }

    private static let englishPrimaryKeys = Set(primary.map(key))
    private static let russianPrimaryKeys = Set(primary.map { key(displayName($0, russian: true)) })

    static func isPrimary(_ genreName: String, russian: Bool = usesRussian) -> Bool {
        (russian ? russianPrimaryKeys : englishPrimaryKeys).contains(key(genreName))
    }

    /// Keep the language of the app independent of the language in which Jellyfin tagged a title.
    static func displayName(_ name: String, russian: Bool = usesRussian) -> String {
        guard russian else { return name }
        if let translated = russianNames[key(name)] { return translated }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"\p{Latin}"#, options: .regularExpression) != nil else { return trimmed }
        // A custom tag has no reliable translation. Retain its own category and sound in Cyrillic.
        return trimmed.applyingTransform(.latinToCyrillic, reverse: false) ?? trimmed
    }

    /// The spellings used for a known genre, including its Russian display name.
    static func equivalentNames(to name: String) -> [String] {
        guard let display = russianNames[key(name)] else { return [] }
        return [display] + (aliasesByRussianName[display] ?? [])
    }

    static func displayNames(_ names: [String], tags: [String]? = nil, russian: Bool = usesRussian) -> [String] {
        var names = names.filter { !isHidden($0) }
        for genre in TaggedGenre.allCases where genre.hasTag(in: tags) && !names.contains(where: genre.matches) {
            names.append(genre.englishName)
        }
        guard russian else { return names }
        var seen = Set<String>()
        return names.map { displayName($0, russian: true) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    static func catalog(_ items: [NamedItem], taggedGenres: Set<TaggedGenre> = [],
                        russian: Bool = usesRussian) -> [JellyfinGenre] {
        var genres = items.filter { !isHidden($0.name) }.map { item in
            if let tagged = TaggedGenre.allCases.first(where: { $0.matches(item.name) }) {
                return JellyfinGenre(name: russian ? tagged.russianName : tagged.englishName, sources: [item])
            }
            return JellyfinGenre(name: displayName(item.name, russian: russian), sources: [item])
        }
        for tagged in TaggedGenre.allCases where taggedGenres.contains(tagged) {
            let name = russian ? tagged.russianName : tagged.englishName
            if !genres.contains(where: { $0.name == name }) { genres.append(JellyfinGenre(name: name, sources: [])) }
        }
        let grouped = merge(genres, russian: russian)
        guard russian else { return grouped }
        // The global genre lists on some servers only register the English id. These names
        // are also used by records that can be found with Genres= but have no registered id.
        return grouped.map { genre in
            guard let aliases = nameBasedBrowseAliases[genre.name] else { return genre }
            let sources = GenreCatalogSource(originals: genre.sources, legacyNames: [genre.name.lowercased()] + aliases)
            return JellyfinGenre(name: genre.name, sources: sources.mergedItems)
        }
    }

    /// A combined Home still sends the original names to each server. IDs from different servers
    /// never go into the same request.
    static func merge(_ genres: [JellyfinGenre], russian: Bool) -> [JellyfinGenre] {
        var indices: [String: Int] = [:]
        var result: [JellyfinGenre] = []
        for genre in genres where !genre.name.isEmpty && !isHidden(genre.name) {
            if let index = indices[genre.id] {
                result[index].sources.append(contentsOf: genre.sources)
            } else {
                indices[genre.id] = result.count
                result.append(genre)
            }
        }
        guard russian else { return result }
        let locale = Locale(identifier: "ru")
        return result.sorted { $0.name.compare($1.name, options: .caseInsensitive, locale: locale) == .orderedAscending }
    }

    private static func key(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "ru"))
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    private static let nameBasedBrowseAliases = [
        "Вестерн": ["Western", "вестерны"],
        "Музыка": ["Music", "музыкальный"],
        "Телефильм": ["TV Movie", "TV Film", "Television Film", "телевизионный фильм"],
    ]

    private static let aliasesByRussianName: [String: [String]] = {
        let definitions: [(String, [String])] = [
            ("Боевик", ["Action", "Боевики", "Экшен", "Экшн"]),
            ("Приключения", ["Adventure", "Приключение", "Приключенческий"]),
            (animationRussian, ["Animation", "Animated", "Мультфильмы", "Анимация"]),
            ("Комедия", ["Comedy", "Комедии"]),
            ("Криминал", ["Crime", "Криминальный"]),
            ("Документальный", ["Documentary", "Документалистика", "Документальное кино", "Документальный фильм"]),
            ("Драма", ["Drama", "Драмы"]),
            ("Семейный", ["Family", "Семейное кино", "Семейный фильм", "Семейные"]),
            ("Фэнтези", ["Fantasy", "Фентези", "Фэнтази"]),
            ("История", ["History", "Historical", "Исторический", "Исторические"]),
            ("Ужасы", ["Horror", "Хоррор"]),
            ("Детектив", ["Mystery", "Detective", "Детективы", "Детективный"]),
            ("Мелодрама", ["Romance", "Романтика", "Мелодрамы"]),
            ("Фантастика", ["Science Fiction", "Sci-Fi", "SciFi", "Научная фантастика", "НФ"]),
            ("Триллер", ["Thriller", "Триллеры"]),
            ("Военный", ["War", "Военные", "Военное кино"]),
            ("Биография", ["Biography", "Biopic", "Биографический"]),
            ("Спорт", ["Sport", "Sports", "Спортивный"]),
            ("Короткометражка", ["Short", "Short Film", "Короткометражный фильм", "Короткометражный"]),
            ("Нуар", ["Film Noir", "Noir", "Фильм-нуар"]),
            ("Боевик и приключения", ["Action & Adventure", "Action and Adventure", "Action/Adventure", "Боевики и приключения"]),
            ("Фантастика и фэнтези", ["Sci-Fi & Fantasy", "Science Fiction & Fantasy", "Sci-Fi and Fantasy", "НФ и фэнтези"]),
            ("Война и политика", ["War & Politics", "War and Politics"]),
            ("Детский", ["Kids", "Children", "Детские"]),
            ("Новости", ["News"]),
            ("Кулинария", ["Food", "Cooking", "Cookery", "Food & Cooking", "Food and Cooking", "Кулинарное шоу"]),
            ("Образование", ["Education", "Educational", "Образовательный"]),
            ("Наука и технологии", ["Science & Technology", "Science and Technology", "Science/Technology"]),
            ("Развлечения", ["Entertainment", "Развлекательный"]),
            ("Образ жизни", ["Lifestyle", "Life Style"]),
            ("Путешествия", ["Travel", "Travelogue", "Путешествие", "Туризм"]),
            ("Погода", ["Weather"]),
            ("Реалити-шоу", ["Reality", "Reality TV", "Реалити"]),
            ("Мыльная опера", ["Soap", "Soap Opera"]),
            ("Концерт", ["Concert", "Концерты"]),
            ("Стендап", ["Stand-up", "Stand-up Comedy", "Стэндап"]),
            ("Чёрная комедия", ["Black Comedy", "Dark Comedy"]),
            ("Романтическая комедия", ["Romantic Comedy", "Rom-Com", "Romcom"]),
            ("Психологический триллер", ["Psychological Thriller"]),
            ("Сверхъестественное", ["Supernatural"]),
            ("Шпионский", ["Spy", "Espionage"]),
            ("Постапокалипсис", ["Post-Apocalyptic", "Post-Apocalypse"]),
        ] + nameBasedBrowseAliases.map { ($0.key, $0.value) }
            + TaggedGenre.allCases.map { ($0.russianName, $0.names) }
        return Dictionary(uniqueKeysWithValues: definitions)
    }()

    private static let russianNames: [String: String] =
        Dictionary(uniqueKeysWithValues: aliasesByRussianName.flatMap { name, aliases in
            Set(([name] + aliases).map(key)).map { ($0, name) }
        })
}

/// A displayed genre and the Jellyfin names and IDs used to find its titles. A name from the
/// legacy facet endpoint or a configured alias can have an empty ID.
nonisolated struct JellyfinGenre: Codable, Hashable, Identifiable, Sendable {
    let name: String
    var sources: [NamedItem]

    var id: String { name.lowercased() }

    var sourceNames: [String] { Self.names(in: sources) }

    var taggedGenre: GenreFilter.TaggedGenre? { GenreFilter.TaggedGenre.allCases.first { $0.matches(name) } }
    var isAnime: Bool { taggedGenre == .anime }

    static func anime(russian: Bool = GenreFilter.usesRussian) -> Self {
        Self(name: russian ? GenreFilter.animeRussian : GenreFilter.animeEnglish, sources: [])
    }

    static func names(in sources: [NamedItem]) -> [String] {
        var seen = Set<String>()
        return sources.map(\.name).filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    static func ids(in sources: [NamedItem]) -> [String]? {
        guard !sources.isEmpty, sources.allSatisfy({ !$0.id.isEmpty }) else { return nil }
        return Set(sources.map(\.id)).sorted()
    }

    func matchesSearch(_ query: String) -> Bool {
        name.localizedStandardContains(query) || sources.contains { $0.name.localizedStandardContains(query) }
            || (taggedGenre?.names.contains { $0.localizedStandardContains(query) } == true)
    }

    func apply(to query: inout ItemQuery, useIDs: Bool = false) {
        if let taggedGenre {
            query.genreTagFilter = GenreTagFilter(scope: .standalone, taggedGenres: [taggedGenre])
        } else if useIDs, let ids = Self.ids(in: sources) {
            query.genreIDs = ids
        } else {
            query.genres = sourceNames
        }
    }

    func browseQuery(limit: Int) -> ItemQuery {
        var query = ItemQuery(includeItemTypes: [.movie, .series], sortBy: "SortName", sortOrder: "Ascending",
                              limit: limit, fields: JellyfinEndpoint.homeRowFields)
        apply(to: &query)
        return query
    }
}

/// The legacy list supplies genre names without an id. Keep the two replies so an unavailable
/// legacy endpoint does not erase the additional names already cached for a profile.
nonisolated struct GenreCatalogSource: Codable, Equatable, Sendable {
    var originals: [NamedItem]
    var legacyNames: [String]? = nil
    var taggedGenres: Set<GenreFilter.TaggedGenre>? = nil

    var mergedItems: [NamedItem] {
        var seen = Set(originals.map { $0.name.lowercased() })
        return originals + (legacyNames ?? []).compactMap { name in
            guard seen.insert(name.lowercased()).inserted else { return nil }
            return NamedItem(id: "", name: name)
        }
    }

    func catalog(russian: Bool = GenreFilter.usesRussian) -> [JellyfinGenre] {
        GenreFilter.catalog(mergedItems, taggedGenres: taggedGenres ?? [], russian: russian)
    }
}

/// A genre can match either a Jellyfin genre or an exact tag. The service sends separate requests
/// because Jellyfin intersects genre and tag parameters.
nonisolated struct GenreTagFilter: Hashable, Sendable {
    enum Scope: Hashable, Sendable { case standalone, alongsideNames, alongsideIDs }

    struct Narrowing: Hashable, Sendable {
        let names: Set<String>
        let taggedGenres: Set<GenreFilter.TaggedGenre>

        func includes(_ item: JellyfinItem) -> Bool {
            item.genres?.contains { name in names.contains(name.lowercased()) || taggedGenres.contains { $0.matches(name) } } == true
                || taggedGenres.contains { $0.hasTag(in: item.tags) }
        }
    }

    let scope: Scope
    let taggedGenres: Set<GenreFilter.TaggedGenre>
    var narrowing: Narrowing? = nil
}
