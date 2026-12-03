import Foundation

/// Genre narrowing for the guide (Sodalite#182). Kept apart from `GuideFilter` because Jellyfin
/// cannot filter CHANNELS by genre: only `/LiveTv/Programs` takes `Genres`, so the matching channel
/// IDs are collected from a program query and the grid is narrowed client-side, like the search.
/// Being separate also keeps it out of the zap line-up, which `GuideFilter` feeds.
struct GuideGenreFilter: Equatable, Sendable {

    enum Scope: String, CaseIterable, Identifiable, Sendable {
        /// Channels whose CURRENT program matches, the same reading as the category chips.
        case now
        /// Channels with a match anywhere in the guide window, e.g. tonight's games.
        case guide

        var id: String { rawValue }
    }

    /// The original guide spellings selected by the user. Rows and matching use their shared genre.
    var genres: Set<String> = []
    var scope: Scope = .now

    var isActive: Bool { !genres.isEmpty }

    private var selectedKeys: Set<String> { Set(genres.compactMap(Self.displayName).map(\.guideFolded)) }

    func isSelected(_ genre: JellyfinGenre) -> Bool { selectedKeys.contains(genre.name.guideFolded) }

    mutating func toggle(_ genre: JellyfinGenre) {
        if isSelected(genre) {
            let key = genre.name.guideFolded
            genres = genres.filter { Self.displayName($0)?.guideFolded != key }
        } else {
            genres.formUnion(genre.sourceNames)
        }
    }

    func matches(_ program: JellyfinProgram) -> Bool {
        guard isActive else { return true }
        let originals = Set(genres.map(\.guideFolded))
        let wanted = selectedKeys
        return (program.genres ?? []).contains { name in
            originals.contains(name.guideFolded)
                || Self.displayName(name).map { wanted.contains($0.guideFolded) } == true
        }
    }

    /// Jellyfin combines the wire names with OR. Keep the names from the guide alongside known aliases.
    func queryValue(availableNames: [String] = []) -> String {
        let wanted = selectedKeys
        let observed = availableNames.filter { name in
            let key = Self.displayName(name)?.guideFolded
            return key.map { wanted.contains($0) } == true
        }
        let aliases = genres.compactMap(Self.displayName).flatMap(GenreFilter.equivalentNames)
        return Self.distinctNames(genres.sorted() + observed + aliases).sorted().joined(separator: "|")
    }

    static func choices(from rawNames: [String]) -> [JellyfinGenre] {
        let entries = distinctNames(rawNames).compactMap { raw in
            displayName(raw).map { JellyfinGenre(name: $0, sources: [NamedItem(id: "", name: raw)]) }
        }
        return GenreFilter.merge(entries, russian: true)
    }

    static func displayName(_ raw: String) -> String? {
        let name = raw.epgDisplayText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !GenreFilter.isHidden(name) else { return nil }
        return GenreFilter.displayName(name, russian: true)
    }

    /// Distinct genre names across `programs`, first spelling wins, in the order a person reads a list.
    static func genreNames(in programs: [JellyfinProgram]) -> [String] {
        distinctNames(programs.flatMap { $0.genres ?? [] })
    }

    static func distinctNames(_ genres: [String]) -> [String] {
        var seen: [String: String] = [:]
        for genre in genres {
            let trimmed = genre.trimmingCharacters(in: .whitespacesAndNewlines)
            // A pipe would split the name in two on the way back to the server.
            guard !trimmed.isEmpty, !trimmed.contains("|") else { continue }
            let key = trimmed.guideFolded
            if seen[key] == nil { seen[key] = trimmed }
        }
        return seen.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

struct LiveTVChannelGroup<Channel>: Identifiable {
    let title: String
    let channels: [Channel]
    var id: String { title.guideFolded }

    static func group(_ channels: [Channel], by genre: (Channel) -> String) -> [Self] {
        var groups: [String: (title: String, channels: [Channel])] = [:]
        for channel in channels {
            let title = genre(channel)
            groups[title.guideFolded, default: (title, [])].channels.append(channel)
        }
        return groups.values.map { Self(title: $0.title, channels: $0.channels) }.sorted { lhs, rhs in
            if lhs.title == LiveTVChannelGenre.unspecified { return false }
            if rhs.title == LiveTVChannelGenre.unspecified { return true }
            return LiveTVChannelGenre.precedes(lhs.title, rhs.title)
        }
    }
}

enum LiveTVChannelGenre {
    static let unspecified = "Без жанра"
    private static let locale = Locale(identifier: "ru")
    private static let programmeTypeNames = [
        "cinema": "Кино", "film": "Кино", "films": "Кино", "movie": "Кино", "movies": "Кино",
        "series": "Сериалы", "tv series": "Сериалы",
        "general": "Общетематические", "religion": "Религия",
    ]

    static func precedes(_ lhs: String, _ rhs: String) -> Bool {
        let order = lhs.compare(rhs, options: [.caseInsensitive, .numeric], locale: locale)
        return order == .orderedSame ? lhs < rhs : order == .orderedAscending
    }

    static func russianNames(_ names: some Sequence<String>) -> [String] {
        var seen = Set<String>()
        return names.compactMap { raw in
            let name = raw.epgDisplayText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let label = programmeTypeNames[name.guideFolded] ?? LibraryChannelCatalog.russianGenreName(name),
                  seen.insert(label.guideFolded).inserted else { return nil }
            return label
        }
    }

    /// Each programme gives a genre one vote, regardless of how many aliases the EPG carries.
    static func mostCommon(in genres: some Sequence<[String]>) -> String? {
        var votes: [String: (name: String, count: Int)] = [:]
        for names in genres {
            for name in russianNames(names) {
                let key = name.guideFolded
                votes[key, default: (name, 0)].count += 1
            }
        }
        return votes.values.min { lhs, rhs in
            lhs.count == rhs.count ? precedes(lhs.name, rhs.name) : lhs.count > rhs.count
        }?.name
    }

    static func declared(on channel: JellyfinChannel) -> String? {
        channel.kind == .radio ? "Радио" : russianNames(channel.genres ?? []).first
    }

    static func programmeGenres(_ program: JellyfinProgram) -> [String] {
        if program.isSports == true { return ["Спорт"] }
        if program.isNews == true { return ["Новости"] }
        if program.isKids == true { return ["Детский"] }
        if let genres = program.genres, !russianNames(genres).isEmpty { return genres }
        if program.isMovie == true { return ["Кино"] }
        if program.isSeries == true { return ["Сериалы"] }
        return []
    }
}

extension String {
    /// XMLTV feeds escape their text once too often, so Jellyfin stores "Food &amp; Cooking" verbatim.
    /// Display only: the server matches `Genres` against the stored value, entity and all, so a
    /// query has to keep sending the raw name. Repeats while it changes, for feeds that escaped twice.
    var epgDisplayText: String {
        var text = self
        for _ in 0..<3 {
            let decoded = text.decodingXMLEntitiesOnce
            if decoded == text { break }
            text = decoded
        }
        return text
    }

    private static let namedXMLEntities: [Substring: Character] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}",
    ]

    private var decodingXMLEntitiesOnce: String {
        guard contains("&") else { return self }
        var result = ""
        var rest = self[...]
        while let amp = rest.firstIndex(of: "&") {
            result += rest[..<amp]
            let afterAmp = rest.index(after: amp)
            // Entities are short; a lone "&" followed by prose is left alone.
            guard let semi = rest[afterAmp...].prefix(10).firstIndex(of: ";") else {
                result.append("&")
                rest = rest[afterAmp...]
                continue
            }
            let name = rest[afterAmp..<semi]
            if let character = Self.decodeEntity(name) {
                result.append(character)
                rest = rest[rest.index(after: semi)...]
            } else {
                result.append("&")
                rest = rest[afterAmp...]
            }
        }
        result += rest
        return result
    }

    private static func decodeEntity(_ name: Substring) -> Character? {
        if let named = namedXMLEntities[name] { return named }
        guard name.first == "#" else { return nil }
        let digits = name.dropFirst()
        let value = digits.first == "x" || digits.first == "X"
            ? UInt32(digits.dropFirst(), radix: 16)
            : UInt32(digits, radix: 10)
        return value.flatMap(Unicode.Scalar.init).map(Character.init)
    }
}

/// Which programs a line-up-wide program query covers.
enum GuideProgramWindow: Equatable, Sendable {
    case airing
    case range(start: Date, end: Date)
}
