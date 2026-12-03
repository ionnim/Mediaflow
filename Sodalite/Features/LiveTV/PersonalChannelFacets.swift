import Foundation

struct PersonalChannelRefinements: Equatable {
    var choices: [PersonalChannelIdea: Set<String>] = [:]
    var minimumRating = 8
    var searchIdeas: Set<PersonalChannelIdea> = []

    func activeIdeas(startingWith ideas: Set<PersonalChannelIdea>) -> Set<PersonalChannelIdea> {
        ideas.union(searchIdeas.filter { !choices[$0, default: []].isEmpty })
    }

    func hasSelection(in ideas: Set<PersonalChannelIdea>) -> Bool {
        ideas.contains(.ratings) || ideas.contains { !choices[$0, default: []].isEmpty }
    }

    mutating func toggle(_ id: String, for idea: PersonalChannelIdea) {
        if choices[idea, default: []].remove(id) == nil { choices[idea, default: []].insert(id) }
    }

    mutating func toggleSearchResult(_ id: String, for idea: PersonalChannelIdea, startingWith ideas: Set<PersonalChannelIdea>) {
        if !ideas.contains(idea) { searchIdeas.insert(idea) }
        toggle(id, for: idea)
    }
}

/// The options and their memberships use only playable series and films the active profile can see.
struct PersonalChannelFacets {
    struct Option: Identifiable {
        enum Artwork {
            case none
            case title(JellyfinItem)
            case person(PersonInfo)
            case company(CatalogProvider?, studioID: String?, sample: JellyfinItem?)
            case genre([JellyfinItem])
        }

        let id: String
        let title: String
        var artwork: Artwork = .none
        var terms: [String] = []

        func matches(_ text: String) -> Bool {
            title.localizedCaseInsensitiveContains(text) || terms.contains { $0.localizedCaseInsensitiveContains(text) }
        }
    }

    private(set) var options: [PersonalChannelIdea: [Option]] = [:]
    private var members: [PersonalChannelIdea: [String: Set<String>]] = [:]

    init(items: [JellyfinItem], details: [JellyfinItem] = [], ideas: Set<PersonalChannelIdea>, favorites: Set<String> = []) {
        let supplemental = Dictionary(details.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let itemsByID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let locale = Locale(identifier: "ru_RU")
        let studios = ideas.contains(.studios) ? CatalogProviders.studios : []
        let services = ideas.contains(.services) ? Self.streamingServices : []
        let studioAliases = Dictionary(studios.flatMap { provider in
            provider.jellyfinStudioNames.map { (Self.key($0), provider) }
        }, uniquingKeysWith: { first, _ in first })
        let studioRank = Dictionary(uniqueKeysWithValues: studios.enumerated().map { (Self.key($0.element.name), $0.offset) })
        let serviceAliases = Dictionary(grouping: services.flatMap { service in
            service.aliases.map { (Self.key($0), service.name) }
        }, by: \.0).mapValues { $0.map(\.1) }

        var decades: Set<Int> = []
        var people: [String: PersonInfo] = [:]
        var personScores: [String: Double] = [:]
        var studioNames: [String: StudioInfo] = [:]

        for item in items {
            let extra = supplemental[item.id]
            let tags = extra?.tags ?? item.tags ?? []
            if ideas.contains(.years), let year = item.productionYear, year > 0 {
                let decade = year / 10 * 10
                decades.insert(decade)
                members[.years, default: [:]][String(decade), default: []].insert(item.id)
            }
            if ideas.contains(.genres) {
                let genres = (item.genres ?? []) + GenreFilter.taggedGenres(in: tags).map(\.russianName)
                for name in genres.compactMap({ LibraryChannelCatalog.russianGenreName($0) }) {
                    members[.genres, default: [:]][name, default: []].insert(item.id)
                }
            }
            if ideas.contains(.people) {
                for (position, person) in (extra?.people ?? item.people ?? []).enumerated() {
                    guard Self.isCastOrDirector(person) else { continue }
                    if people[person.id]?.primaryImageTag == nil { people[person.id] = person }
                    let isFeatured = person.type?.lowercased() == "director" || position < 5
                    let score = (isFeatured ? 3.0 : 1.0) + (item.communityRating ?? 0) / 10
                    if members[.people, default: [:]][person.id, default: []].insert(item.id).inserted {
                        personScores[person.id, default: 0] += score
                    }
                }
            }
            if ideas.contains(.studios) || ideas.contains(.services) {
                let credits = extra?.studios ?? item.studios ?? []
                if ideas.contains(.studios) {
                    for credit in credits {
                        let name = credit.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty else { continue }
                        let known = studioAliases[Self.key(name)]
                        let id = Self.key(known?.name ?? name)
                        if studioNames[id]?.id == nil {
                            studioNames[id] = StudioInfo(id: credit.id, name: known?.name ?? name)
                        }
                        members[.studios, default: [:]][id, default: []].insert(item.id)
                    }
                }
                if ideas.contains(.services) {
                    for name in credits.map(\.name) + tags {
                        for service in serviceAliases[Self.key(name), default: []] {
                            members[.services, default: [:]][service, default: []].insert(item.id)
                        }
                    }
                }
            }
        }

        func alphabetically(_ a: String, _ b: String) -> Bool {
            a.compare(b, options: [.caseInsensitive, .numeric], locale: locale) == .orderedAscending
        }
        func samples(_ ids: Set<String>, preferWide: Bool, limit: Int) -> [JellyfinItem] {
            let pictorial = ids.compactMap { itemsByID[$0] }.filter {
                $0.imageTags?.primary != nil || $0.backdropImageTags?.isEmpty == false
            }
            return Array(pictorial.sorted { a, b in
                let artworkA = preferWide ? a.backdropImageTags?.isEmpty == false : a.imageTags?.primary != nil
                let artworkB = preferWide ? b.backdropImageTags?.isEmpty == false : b.imageTags?.primary != nil
                if artworkA != artworkB { return artworkA }
                if a.communityRating != b.communityRating { return (a.communityRating ?? 0) > (b.communityRating ?? 0) }
                return a.id < b.id
            }.prefix(limit))
        }

        options[.years] = decades.sorted(by: >).map { .init(id: String($0), title: "\($0)-е") }
        options[.genres] = (members[.genres] ?? [:]).keys.sorted(by: alphabetically).map { name in
            .init(id: name, title: name, artwork: .genre(samples(members[.genres]?[name] ?? [], preferWide: false, limit: 2)))
        }
        options[.people] = people.values.sorted { a, b in
            let aScore = personScores[a.id, default: 0], bScore = personScores[b.id, default: 0]
            if aScore != bScore { return aScore > bScore }
            if a.name == b.name { return a.id < b.id }
            return alphabetically(a.name, b.name)
        }.map { .init(id: $0.id, title: $0.name, artwork: .person($0)) }
        options[.services] = services.compactMap { service in
            guard let ids = members[.services]?[service.name], !ids.isEmpty else { return nil }
            return .init(id: service.name, title: service.name,
                         artwork: .company(service.provider, studioID: nil, sample: samples(ids, preferWide: true, limit: 1).first),
                         terms: service.aliases)
        }

        let eligibleStudios = (members[.studios] ?? [:]).compactMap { id, ids -> (id: String, info: StudioInfo, ids: Set<String>)? in
            guard let info = studioNames[id] else { return nil }
            let hasShow = ids.contains { itemsByID[$0]?.type == .series }
            let movieCount = ids.lazy.filter { itemsByID[$0]?.type == .movie }.count
            return movieCount >= 10 || hasShow ? (id, info, ids) : nil
        }
        options[.studios] = eligibleStudios.sorted { a, b in
            let aRank = studioRank[a.id] ?? .max, bRank = studioRank[b.id] ?? .max
            if aRank != bRank { return aRank < bRank }
            if a.ids.count != b.ids.count { return a.ids.count > b.ids.count }
            return alphabetically(a.info.name, b.info.name)
        }.map { entry in
            let provider = studioAliases[entry.id]
            return .init(id: entry.id, title: entry.info.name,
                         artwork: .company(provider, studioID: entry.info.id, sample: samples(entry.ids, preferWide: true, limit: 1).first),
                         terms: provider?.jellyfinStudioNames ?? [])
        }
        for idea in ideas {
            guard let type = idea.titleType else { continue }
            let eligible = items.filter { $0.type == type }
            let ordered = eligible.filter { favorites.contains($0.id) } + eligible.filter { !favorites.contains($0.id) }
            options[idea] = ordered.map { .init(id: $0.id, title: $0.name, artwork: .title($0), terms: $0.originalTitle.map { [$0] } ?? []) }
        }
    }

    func matching(_ items: [JellyfinItem], ideas: Set<PersonalChannelIdea>, refinements: PersonalChannelRefinements,
                  titlesCreditedToPeople: Set<String>? = nil) -> [JellyfinItem] {
        guard refinements.hasSelection(in: ideas) else { return [] }
        let byCategory = ideas.compactMap { idea -> Set<String>? in
            let selected = refinements.choices[idea] ?? []
            guard idea.titleType == nil, !selected.isEmpty else { return nil }
            if idea == .people, let titlesCreditedToPeople { return titlesCreditedToPeople }
            return selected.reduce(into: Set<String>()) { $0.formUnion(members[idea]?[$1] ?? []) }
        }
        let rating = ideas.contains(.ratings) ? Double(refinements.minimumRating) : nil
        let pickedMovies = ideas.contains(.movies) ? refinements.choices[.movies] ?? [] : []
        let pickedShows = ideas.contains(.shows) ? refinements.choices[.shows] ?? [] : []
        let hasSharedCriteria = rating != nil || !byCategory.isEmpty

        return items.filter { item in
            if let rating, (item.communityRating ?? 0) < rating { return false }
            guard byCategory.allSatisfy({ $0.contains(item.id) }) else { return false }
            let picked = item.type == .movie ? pickedMovies : pickedShows
            return picked.isEmpty ? hasSharedCriteria : picked.contains(item.id)
        }
    }

    static func isCastOrDirector(_ person: PersonInfo) -> Bool {
        let role = person.type?.lowercased()
        return role == "actor" || role == "director"
    }

    private struct Service {
        let name: String
        let provider: CatalogProvider?
        let aliases: [String]
    }

    private static let streamingServices = CatalogProviders.networks.filter { $0.tmdbWatchProviderID != nil }
        .map { Service(name: $0.name, provider: $0, aliases: $0.jellyfinStudioNames) } + [
            Service(name: "Кинопоиск", provider: nil, aliases: ["Кинопоиск", "Кинопоиск HD", "Kinopoisk", "Kinopoisk HD"]),
            Service(name: "Иви", provider: nil, aliases: ["Иви", "Ivi", "Иви Originals"]),
            Service(name: "Okko", provider: nil, aliases: ["Okko", "Окко", "Okko Studios"]),
            Service(name: "Wink", provider: nil, aliases: ["Wink", "Wink Originals"]),
            Service(name: "KION", provider: nil, aliases: ["KION", "KION Originals"]),
            Service(name: "START", provider: nil, aliases: ["START", "Start Studio", "Старт"]),
            Service(name: "PREMIER", provider: nil, aliases: ["PREMIER", "Премьер"])
        ]

    private static func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
