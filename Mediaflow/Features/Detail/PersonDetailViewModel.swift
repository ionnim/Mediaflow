import Foundation
import Observation

/// Source-neutral person header. TMDB supplies the richer version through Seerr, Jellyfin's own
/// person item supplies the reduced one when Seerr is absent or unreachable (upstream #57).
struct PersonProfile: Equatable, Sendable {
    var name: String
    var biography: String?
    var knownForDepartment: String?
    /// TMDB profile path, set only on the Seerr-sourced profile.
    var tmdbProfilePath: String?
    /// Also available when Seerr supplied the biography and Jellyfin knows this person.
    var jellyfinPersonID: String?
    var jellyfinPhotoID: String?
    var jellyfinImageTag: String?

    init(seerr detail: SeerrPersonDetail, libraryPerson: JellyfinItem?) {
        name = detail.name
        biography = detail.biography.flatMap { biography in
            biography.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : biography
        } ?? libraryPerson?.overview
        knownForDepartment = detail.knownForDepartment
        tmdbProfilePath = detail.profilePath
        jellyfinPersonID = libraryPerson?.id
        jellyfinPhotoID = libraryPerson?.id
        jellyfinImageTag = libraryPerson?.imageTags?.primary
    }

    init(jellyfin item: JellyfinItem) {
        name = item.name
        biography = item.overview
        jellyfinPersonID = item.id
        jellyfinPhotoID = item.id
        jellyfinImageTag = item.imageTags?.primary
    }

    init(library person: LibraryPerson) {
        name = person.name
        jellyfinPersonID = person.id
        jellyfinPhotoID = person.id
        jellyfinImageTag = person.imageTag
    }
}

enum PersonFilmographyEntry: Identifiable, Hashable {
    case library(JellyfinItem)
    case catalog(SeerrMedia)

    var id: String {
        switch self {
        case .library(let item):
            guard let tmdbID = item.tmdbID else { return "library-\(item.originKey)" }
            let type: SeerrMediaType = item.type == .series ? .tv : .movie
            return "\(type.rawValue)-\(tmdbID)"
        case .catalog(let media):
            return media.stableKey
        }
    }

    var releaseDate: String {
        switch self {
        case .library(let item): item.premiereDate ?? item.productionYear.map(String.init) ?? ""
        case .catalog(let media): media.releaseDate ?? media.firstAirDate ?? ""
        }
    }
}

@MainActor
@Observable
final class PersonDetailViewModel {
    private(set) var profile: PersonProfile?
    private(set) var filmography: [PersonFilmographyEntry] = []
    private(set) var library: PersonLibraryResults = .empty
    private(set) var isLoading = true
    private(set) var errorMessage: String?
    private(set) var filmographyState: FilmographyState = .loaded
    private(set) var isFavorite = false
    private(set) var isUpdatingFavorite = false

    /// What the page can say about the TMDB half. `hidden` is Seerr not connected:
    /// there is no filmography to be missing, so the heading goes rather than claiming the person
    /// has no titles. `unavailable` is Seerr switched on and unable to deliver, which the page says
    /// out loud instead of reading like an app that cannot show a filmography at all (upstream #143).
    enum FilmographyState: Equatable {
        case loaded
        case hidden
        case unavailable(String)
    }

    private let itemService: JellyfinItemServiceProtocol
    private let mediaService: SeerrMediaServiceProtocol
    private let searchService: SeerrSearchServiceProtocol
    private let isSeerrConnected: Bool
    private let userID: String?
    private let serverID: String
    private let russian: Bool
    /// Kept so a retry does not pay for the id translation a second time.
    private var resolvedTMDBID: Int?
    private var favoriteIDs: Set<String> = []
    private var readFavoriteIDs: Set<String> = []

    init(
        itemService: JellyfinItemServiceProtocol,
        mediaService: SeerrMediaServiceProtocol,
        searchService: SeerrSearchServiceProtocol,
        isSeerrConnected: Bool,
        userID: String?,
        serverID: String = "",
        russian: Bool = PersonName.usesRussian
    ) {
        self.itemService = itemService
        self.mediaService = mediaService
        self.searchService = searchService
        self.isSeerrConnected = isSeerrConnected
        self.userID = userID
        self.serverID = serverID
        self.russian = russian
    }

    /// `tmdbID` from a Seerr-sourced entry point, `jellyfinPersonID` from a library cast row; the
    /// page is opened with whichever one the caller had and resolves the other side here.
    /// `sourceTMDBID` is the title the tap came from, used only to tell same-named people apart.
    func load(tmdbID: Int?, jellyfinPersonID: String?, name: String, sourceTMDBID: Int? = nil) async {
        isLoading = true
        errorMessage = nil
        filmographyState = .loaded
        let catalogID = tmdbID ?? resolvedTMDBID
        async let snapshot = lookupDirectory(refresh: false)
        let directory: PersonDirectory?
        let libraryPersonID: String?
        let person: JellyfinItem?
        if let jellyfinPersonID {
            // A cast or Spotlight tap already identifies this server's person. Start the
            // live detail request while the cached directory is still being decoded.
            libraryPersonID = jellyfinPersonID
            person = await loadLibraryPerson(personID: jellyfinPersonID)
            guard !Task.isCancelled else { return }
            if let person, person.id == jellyfinPersonID, person.type == .person {
                var header = PersonProfile(jellyfin: person)
                header.name = PersonName.display(LibraryPerson(person).names + [name], russian: russian)
                profile = header
            }
            directory = await snapshot
        } else {
            directory = await snapshot
            let initialProvider = PersonProviderIDs(tmdbID: catalogID)
            let cachedMatches = directory?.candidates(ids: initialProvider, names: [name]) ?? []
            let identified = cachedMatches.filter { $0.identity.identifies(initialProvider) }
            if let cached = PersonLibrary.preferred(identified, russian: russian) {
                libraryPersonID = cached.id
            } else {
                libraryPersonID = await resolveLibraryPersonID(jellyfinPersonID: nil, tmdbID: catalogID, name: name)
            }
            person = await loadLibraryPerson(personID: libraryPersonID)
        }
        guard !Task.isCancelled else { return }
        let seed = person.map(LibraryPerson.init) ?? libraryPersonID.flatMap { directory?.byID[$0] }
        let provider = PersonProviderIDs(tmdbID: catalogID ?? seed?.identity.tmdbID)
        let rawName = seed?.name ?? name
        let initialMatches = knownPeople(seed: seed, provider: provider, catalog: nil, directory: directory, searched: [])
        let initialIDs = personIDs(matches: initialMatches, fallback: libraryPersonID)
        async let libraryTitles = loadLibrary(personIDs: initialIDs)
        async let seerrSide = loadSeerr(tmdbID: provider.tmdbID, people: initialMatches, name: rawName,
                                       sourceTMDBID: sourceTMDBID, directory: directory)
        let titles = await libraryTitles
        guard !Task.isCancelled else { return }
        // Avoid exposing a namesake while Seerr is still checking multiple aliases.
        if let jellyfinPersonID, profile != nil, initialIDs == [jellyfinPersonID] {
            library = titles
        }
        let seerr = await seerrSide
        guard !Task.isCancelled else { return }
        let catalog = seerr.detail
        let identified = PersonProviderIDs(tmdbID: catalog?.id ?? provider.tmdbID, imdbID: catalog?.imdbId)

        var matches = initialMatches
        if let userID, let catalog {
            let names = aliasSearchTerms(catalog)
            let found = await PersonLibrary.searchAliasNames(itemService: itemService, userID: userID,
                                                             names: names, excluding: matches)
            matches = knownPeople(seed: seed, provider: identified, catalog: catalog, directory: directory,
                                  searched: matches + found)
        }
        guard !Task.isCancelled else { return }
        let hydratedIDs = personIDs(matches: matches, fallback: libraryPersonID)
        async let extraDetails = loadDetails(personIDs: hydratedIDs.filter { $0 != libraryPersonID })
        let hydratedTitles = hydratedIDs == initialIDs ? titles : await loadLibrary(personIDs: hydratedIDs)
        var details = (person.map { [$0] } ?? []) + (await extraDetails)
        guard !Task.isCancelled else { return }
        publish(titles: hydratedTitles, details: details, matches: matches, seerr: seerr)
        isLoading = false

        if directory?.isFresh != true, seed != nil || identified.tmdbID != nil,
           let refreshed = await lookupDirectory(refresh: true) {
            let resolved = knownPeople(seed: seed, provider: identified, catalog: catalog,
                                       directory: refreshed, searched: matches)
            let ids = personIDs(matches: resolved, fallback: libraryPersonID)
            guard !Task.isCancelled else { return }
            var updated = hydratedTitles
            if ids != hydratedIDs {
                async let newDetails = loadDetails(personIDs: ids.filter { !hydratedIDs.contains($0) })
                updated = await loadLibrary(personIDs: ids)
                details += await newDetails
                guard !Task.isCancelled, !updated.isEmpty || library.isEmpty else { return }
                publish(titles: updated, details: details, matches: resolved, seerr: seerr)
            }

            if isSeerrConnected, catalog == nil || (ids != hydratedIDs && catalog?.imdbId == nil) {
                // Refresh can resolve an IMDb collision even if the actor's library IDs stay the same.
                let recovered = await loadSeerr(tmdbID: provider.tmdbID, people: resolved, name: rawName,
                                                sourceTMDBID: sourceTMDBID, directory: refreshed)
                if !Task.isCancelled, recovered.detail != nil {
                    publish(titles: updated, details: details, matches: resolved, seerr: recovered)
                }
            }
        }
    }

    private func publish(titles: PersonLibraryResults, details: [JellyfinItem],
                         matches: [LibraryPerson], seerr: SeerrOutcome) {
        library = titles
        for item in details where readFavoriteIDs.insert(item.id).inserted && item.userData?.isFavorite == true {
            favoriteIDs.insert(item.id)
        }
        if !isUpdatingFavorite { isFavorite = !favoriteIDs.isEmpty }
        errorMessage = nil
        let people = PersonLibrary.uniquePeople(details.map(LibraryPerson.init) + matches)
        let canonical = PersonLibrary.preferred(people, russian: russian)
        let item = details.first { $0.id == canonical?.id } ?? details.first

        switch seerr {
        case .loaded(let detail, let credits):
            filmographyState = .loaded
            profile = PersonProfile(seerr: detail, libraryPerson: item)
            filmography = Self.computeFilmography(from: credits, library: titles)
        case .unavailable(let reason, let silent):
            filmographyState = silent ? .hidden : .unavailable(reason)
            profile = item.map(PersonProfile.init(jellyfin:)) ?? canonical.map(PersonProfile.init(library:))
            filmography = []
            if profile == nil && library.isEmpty {
                errorMessage = reason
            }
        }
        let photo = canonical.flatMap { $0.imageTag == nil ? nil : $0 } ?? people.first { $0.imageTag != nil }
        let names = (canonical?.names ?? []) + people.flatMap(\.names) + (seerr.detail?.names ?? [])
        if !names.isEmpty { profile?.name = PersonName.display(names, russian: russian) }
        profile?.jellyfinPersonID = canonical?.id
        if let photo {
            profile?.jellyfinPhotoID = photo.id
            profile?.jellyfinImageTag = photo.imageTag
        }
    }

    func toggleFavorite() async {
        guard let userID, let personID = profile?.jellyfinPersonID, !isUpdatingFavorite else { return }
        let favorite = !isFavorite
        let targets = favorite ? [personID] : favoriteIDs.sorted()
        isUpdatingFavorite = true
        isFavorite = favorite
        defer {
            isFavorite = !favoriteIDs.isEmpty
            isUpdatingFavorite = false
        }
        var changed = false
        for id in targets {
            do {
                try await itemService.setFavorite(userID: userID, itemID: id, isFavorite: favorite)
                if favorite { favoriteIDs.insert(id) } else { favoriteIDs.remove(id) }
                changed = true
            } catch { continue }
        }
        if changed {
            NotificationCenter.default.post(name: .homeFavoritesDidChange, object: nil)
        }
    }

    private enum SeerrOutcome {
        case loaded(SeerrPersonDetail, SeerrPersonCredits?)
        /// Carries the message to show if the Jellyfin side turns up nothing either. `silent` marks
        /// the switched-off case, the one failure the page drops rather than explains.
        case unavailable(String, silent: Bool)

        var detail: SeerrPersonDetail? {
            if case .loaded(let detail, _) = self { return detail }
            return nil
        }
    }

    private func knownPeople(seed: LibraryPerson?, provider: PersonProviderIDs, catalog: SeerrPersonDetail?,
                             directory: PersonDirectory?, searched: [LibraryPerson]) -> [LibraryPerson] {
        let names = (seed?.names ?? []) + (catalog?.names ?? [])
        let knownAliases = (seed?.originalName.map { [$0] } ?? []) + (catalog?.names ?? [])
        let candidates = (directory?.candidates(ids: provider, names: names) ?? [])
            + (seed.map { directory?.candidates(ids: $0.identity, names: $0.names) ?? [] } ?? []) + searched
        return PersonLibrary.aliases(of: seed, in: candidates, catalogID: provider,
                                     names: knownAliases, birthDate: catalog?.birthday)
    }

    private func aliasSearchTerms(_ catalog: SeerrPersonDetail) -> [String] {
        let names = catalog.names
        let localized = names.filter(PersonName.isRussian).prefix(2)
        let originals = names.filter { $0.range(of: #"\p{Latin}"#, options: .regularExpression) != nil }.prefix(2)
        return Array(localized) + Array(originals)
    }

    private func personIDs(matches: [LibraryPerson], fallback: String?) -> [String] {
        Set(matches.map(\.id) + (fallback.map { [$0] } ?? [])).sorted()
    }

    private func lookupDirectory(refresh: Bool) async -> PersonDirectory? {
        guard let userID else { return nil }
        return await itemService.peopleDirectory(userID: userID, serverID: serverID, refresh: refresh)
    }

    private func loadSeerr(
        tmdbID: Int?,
        people: [LibraryPerson],
        name: String,
        sourceTMDBID: Int?,
        directory: PersonDirectory?
    ) async -> SeerrOutcome {
        guard isSeerrConnected else {
            return .unavailable(String(
                localized: "person.seerrNotConnected",
                defaultValue: "Seerr is not connected. Connect Seerr in Settings to view this page."
            ), silent: true)
        }
        var ids = tmdbID.map { [$0] } ?? []
        for id in people.compactMap(\.identity.tmdbID) where !ids.contains(id) {
            ids.append(id)
        }
        if ids.isEmpty, let found = await searchedTMDBID(name: name, sourceTMDBID: sourceTMDBID) {
            ids.append(found)
        }
        let expectedIMDbID = people.lazy.compactMap(\.identity.imdbID).first
        var firstError: Error?
        var alternatives: [(person: SeerrPersonDetail, local: LibraryPerson)] = []
        for id in ids where !Task.isCancelled {
            do {
                async let detail = mediaService.personDetail(tmdbID: id)
                async let credits = mediaService.personCredits(tmdbID: id)
                let person = try await detail
                let actualIMDbID = PersonProviderIDs(tmdbID: nil, imdbID: person.imdbId).imdbID
                if let expectedIMDbID, expectedIMDbID != actualIMDbID {
                    if let local = people.first(where: {
                        $0.identity.tmdbID == id && PersonName.matchesPublishedNames($0.names, person.names)
                    }) {
                        alternatives.append((person, local))
                    }
                    continue
                }
                if expectedIMDbID != nil,
                   !people.contains(where: {
                       $0.identity.tmdbID == id || PersonName.matchesPublishedNames($0.names, person.names)
                   }) { continue }
                resolvedTMDBID = id
                return .loaded(person, try? await credits)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let expectedIMDbID {
            for (person, local) in alternatives where !Task.isCancelled {
                if person.imdbId != nil {
                    guard await imdbBelongsToAnotherPerson(expectedIMDbID, local: local, directory: directory) else {
                        continue
                    }
                }
                resolvedTMDBID = person.id
                return .loaded(person, try? await mediaService.personCredits(tmdbID: person.id))
            }
        }
        return .unavailable(firstError.map { ErrorText.user(for: $0) } ?? String(
            localized: "person.noTmdbID",
            defaultValue: "This person could not be matched to TMDB, so there is no filmography to show."
        ), silent: false)
    }

    /// A Jellyfin IMDb value can be copied from a second person. Confirm its owner through Seerr
    /// before trusting a disagreeing TMDB profile that matches the selected person's name.
    private func imdbBelongsToAnotherPerson(_ imdbID: String, local: LibraryPerson,
                                           directory: PersonDirectory?) async -> Bool {
        let candidates = directory?.candidates(ids: local.identity, names: []) ?? []
        for candidate in candidates where candidate.identity.imdbID == imdbID && !Task.isCancelled {
            guard let tmdbID = candidate.identity.tmdbID, tmdbID != local.identity.tmdbID,
                  !PersonName.namesMatch(candidate.names, local.names),
                  let person = try? await mediaService.personDetail(tmdbID: tmdbID),
                  PersonProviderIDs(tmdbID: nil, imdbID: person.imdbId).imdbID == imdbID,
                  PersonName.matchesPublishedNames(candidate.names, person.names),
                  !PersonName.matchesPublishedNames(local.names, person.names) else { continue }
            return true
        }
        return false
    }

    private func resolveLibraryPersonID(
        jellyfinPersonID: String?,
        tmdbID: Int?,
        name: String
    ) async -> String? {
        guard let userID else { return nil }
        return await PersonLibrary.resolvePersonID(
            itemService: itemService,
            userID: userID,
            jellyfinPersonID: jellyfinPersonID,
            name: name,
            tmdbID: tmdbID
        )
    }

    private func loadLibrary(personIDs: [String]) async -> PersonLibraryResults {
        guard let userID else { return .empty }
        return await PersonLibrary.load(itemService: itemService, userID: userID, personIDs: personIDs)
    }

    private func loadLibraryPerson(personID: String?) async -> JellyfinItem? {
        guard let userID, let personID else { return nil }
        return try? await itemService.getItemDetail(userID: userID, itemID: personID)
    }

    private func loadDetails(personIDs: [String]) async -> [JellyfinItem] {
        var details: [JellyfinItem] = []
        for id in personIDs {
            guard !Task.isCancelled else { break }
            if let item = await loadLibraryPerson(personID: id) { details.append(item) }
        }
        return details
    }

    private func searchedTMDBID(name: String, sourceTMDBID: Int?) async -> Int? {
        let query = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        guard let results = try? await searchService.search(query: query, page: 1) else { return nil }
        return PersonTMDBMatch.resolve(in: results.people, name: query, sourceTMDBID: sourceTMDBID)
    }

    /// Prefer the library's card when the same title appears in the cast or crew credits.
    static func computeFilmography(
        from credits: SeerrPersonCredits?, library: PersonLibraryResults = .empty
    ) -> [PersonFilmographyEntry] {
        let catalog = ((credits?.cast ?? []) + (credits?.crew ?? []))
            .filter { $0.mediaType == .movie || $0.mediaType == .tv }
        let all = (library.movies + library.series).map(PersonFilmographyEntry.library)
            + catalog.map(PersonFilmographyEntry.catalog)
        var seen = Set<String>()
        return all.filter { seen.insert($0.id).inserted }.sorted { $0.releaseDate > $1.releaseDate }
    }
}
