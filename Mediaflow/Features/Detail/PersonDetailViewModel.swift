import Foundation
import NaturalLanguage
import Observation

/// Source-neutral person header. TMDB supplies the richer version through Seerr, Jellyfin's own
/// person item supplies the reduced one when Seerr is absent or unreachable (upstream #57).
struct PersonProfile: Equatable, Sendable {
    var knownForDepartment: String?
    /// TMDB profile path, set only on the Seerr-sourced profile.
    var tmdbProfilePath: String?
    /// Also available when Seerr supplied the biography and Jellyfin knows this person.
    var jellyfinPersonID: String?

    init(seerr detail: SeerrPersonDetail, libraryPerson: JellyfinItem?) {
        knownForDepartment = detail.knownForDepartment
        tmdbProfilePath = detail.profilePath
        jellyfinPersonID = libraryPerson?.id
    }

    init(jellyfin item: JellyfinItem) {
        jellyfinPersonID = item.id
    }

    init(library person: LibraryPerson) {
        jellyfinPersonID = person.id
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
    private(set) var headingName: String?
    private(set) var biography: String?
    private(set) var isResolvingBiography = false
    private(set) var portrait: PersonPortrait?
    private(set) var isResolvingPortrait = true
    private(set) var filmography: [PersonFilmographyEntry] = []
    private(set) var library: PersonLibraryResults = .empty
    private(set) var isLoading = true
    private(set) var errorMessage: String?
    private(set) var filmographyState: FilmographyState = .loaded
    private(set) var isFavorite = false
    private(set) var isUpdatingFavorite = false
    var canFavorite: Bool { userID != nil && profile?.jellyfinPersonID != nil }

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
    @ObservationIgnored var spotlightName: ((LibraryPerson) async -> String?)?
    /// Kept so a retry does not pay for the id translation a second time.
    private var resolvedTMDBID: Int?
    private var fallbackBiography: String?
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
    func load(tmdbID: Int?, jellyfinPersonID: String?, name: String, confirmedName: String? = nil,
              sourceTMDBID: Int? = nil, sourcePortrait: PersonPortrait? = nil) async {
        if errorMessage != nil {
            headingName = nil
            biography = nil
            fallbackBiography = nil
            if case .tmdb = portrait { portrait = nil }
        }
        isLoading = true
        errorMessage = nil
        filmographyState = .loaded
        setHeading(confirmedName)
        isResolvingBiography = russian && biography == nil
        isResolvingPortrait = portrait == nil
        setLibraryPortrait(sourcePortrait)
        var fallbackNames = [name]
        defer {
            if !Task.isCancelled {
                if headingName == nil {
                    setHeading(PersonName.display(fallbackNames, russian: russian))
                }
                if russian, biography == nil { biography = fallbackBiography }
                isResolvingBiography = false
                // Allow the catalog photo once the server and its refreshed person matches have been checked.
                if portrait == nil {
                    portrait = sourcePortrait ?? PersonPortrait(tmdbPath: profile?.tmdbProfilePath)
                }
                isResolvingPortrait = false
            }
        }
        let catalogID = tmdbID ?? resolvedTMDBID
        // A Jellyfin link identifies the person before the directory and catalog are available.
        async let directTitles = loadDirectTitles(personID: jellyfinPersonID)
        async let snapshot = lookupDirectory(refresh: false)
        let directory: PersonDirectory?
        let libraryPersonID: String?
        let person: JellyfinItem?
        if let jellyfinPersonID {
            // A cast or Spotlight tap already identifies this server's person. Start the
            // live detail request while the cached directory is still being decoded.
            libraryPersonID = jellyfinPersonID
            person = await loadLibraryPerson(personID: jellyfinPersonID)
            await publishLibraryHeader(person)
            guard !Task.isCancelled else { return }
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
            await publishLibraryHeader(person)
        }
        guard !Task.isCancelled else { return }
        let seed = person.map(LibraryPerson.init) ?? libraryPersonID.flatMap { directory?.byID[$0] }
        let provider = PersonProviderIDs(tmdbID: catalogID ?? seed?.identity.tmdbID)
        let rawName = seed?.name ?? name
        fallbackNames = [rawName, name]
        let initialMatches = knownPeople(seed: seed, provider: provider, catalog: nil, directory: directory, searched: [])
        setLibraryPortrait(initialMatches.lazy.compactMap(\.portrait).first)
        let initialIDs = jellyfinPersonID.map { [$0] } ?? personIDs(matches: initialMatches, fallback: libraryPersonID)
        async let seerrSide = loadSeerr(tmdbID: provider.tmdbID, people: initialMatches, name: rawName,
                                       sourceTMDBID: sourceTMDBID, directory: directory)
        let initialNames = russian && isSeerrConnected ? [] : initialMatches.flatMap(\.names)
        await resolveHeading(names: initialNames, people: initialMatches, catalog: nil)
        let titles: PersonLibraryResults
        if jellyfinPersonID != nil {
            titles = await directTitles
        } else {
            // Wait for identity checks before showing name-based results.
            titles = await loadLibrary(personIDs: initialIDs)
        }
        guard !Task.isCancelled else { return }
        let seerr = await seerrSide
        guard !Task.isCancelled else { return }
        let catalog = seerr.detail
        fallbackNames += catalog?.names ?? []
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
        await publish(titles: hydratedTitles, details: details, matches: matches, seerr: seerr)
        guard !Task.isCancelled else { return }
        isLoading = false

        if directory?.isFresh != true, seed != nil || identified.tmdbID != nil,
           let refreshed = await lookupDirectory(refresh: true) {
            let resolved = knownPeople(seed: seed, provider: identified, catalog: catalog,
                                       directory: refreshed, searched: matches)
            let ids = personIDs(matches: resolved, fallback: libraryPersonID)
            guard !Task.isCancelled else { return }
            setLibraryPortrait(resolved.lazy.compactMap { refreshed.byID[$0.id]?.portrait ?? $0.portrait }.first)
            await resolveHeading(names: resolved.flatMap(\.names) + (catalog?.names ?? []),
                                 people: resolved, catalog: catalog)
            guard !Task.isCancelled else { return }
            var updated = hydratedTitles
            if ids != hydratedIDs {
                async let newDetails = loadDetails(personIDs: ids.filter { !hydratedIDs.contains($0) })
                updated = await loadLibrary(personIDs: ids)
                details += await newDetails
                guard !Task.isCancelled, !updated.isEmpty || library.isEmpty else { return }
                await publish(titles: updated, details: details, matches: resolved, seerr: seerr)
            }

            if isSeerrConnected, catalog == nil || (ids != hydratedIDs && catalog?.imdbId == nil) {
                // Refresh can resolve an IMDb collision even if the actor's library IDs stay the same.
                let recovered = await loadSeerr(tmdbID: provider.tmdbID, people: resolved, name: rawName,
                                                sourceTMDBID: sourceTMDBID, directory: refreshed)
                if !Task.isCancelled, let detail = recovered.detail {
                    fallbackNames += detail.names
                    await publish(titles: updated, details: details, matches: resolved, seerr: recovered)
                }
            }
        }
    }

    private func setHeading(_ name: String?) {
        guard !Task.isCancelled, headingName == nil,
              let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return }
        headingName = name
    }

    private func setLibraryPortrait(_ candidate: PersonPortrait?) {
        guard !Task.isCancelled, portrait == nil, case .jellyfin = candidate else { return }
        portrait = candidate
        isResolvingPortrait = false
    }

    private func publishBiography(_ candidates: [String?]) {
        guard !Task.isCancelled, !russian || biography == nil else { return }
        let texts = candidates.compactMap { candidate -> String? in
            let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines)
            return text?.isEmpty == false ? text : nil
        }
        if !russian {
            biography = texts.first
        } else if let translated = texts.first(where: { NLLanguageRecognizer.dominantLanguage(for: $0) == .russian }) {
            biography = translated
            isResolvingBiography = false
        } else if let original = texts.first {
            // Hold the original while Seerr and the other verified Jellyfin records are checked.
            fallbackBiography = original
        }
    }

    /// Keep a spelling already shown by the selected credit or confirmed while loading.
    /// A transliteration is only a fallback after the available metadata has been checked.
    private func resolveHeading(names: [String], people: [LibraryPerson], catalog: SeerrPersonDetail?) async {
        guard headingName == nil, !Task.isCancelled else { return }
        if !russian {
            setHeading(names.first { !$0.isEmpty && !PersonName.isRussian($0) })
            return
        }
        if let russianName = PersonName.russianSpelling(in: names) {
            setHeading(russianName)
            return
        }
        let catalogIDs = catalog.map { PersonProviderIDs(tmdbID: $0.id, imdbID: $0.imdbId) }
        let spelling = await PersonRussianNames.preferred(people: people, catalog: catalogIDs,
                                                          catalogBirthday: catalog?.birthday, spotlightName: spotlightName)
        setHeading(spelling)
    }

    private func publishLibraryHeader(_ item: JellyfinItem?) async {
        guard let item, !Task.isCancelled else { return }
        profile = PersonProfile(jellyfin: item)
        publishBiography([item.overview])
        readFavorites([item])
        let person = LibraryPerson(item)
        setLibraryPortrait(person.portrait)
        let names = russian && isSeerrConnected ? [] : person.names
        await resolveHeading(names: names, people: [person], catalog: nil)
    }

    private func readFavorites(_ details: [JellyfinItem]) {
        for item in details where readFavoriteIDs.insert(item.id).inserted && item.userData?.isFavorite == true {
            favoriteIDs.insert(item.id)
        }
        if !isUpdatingFavorite { isFavorite = !favoriteIDs.isEmpty }
    }

    private func publish(titles: PersonLibraryResults, details: [JellyfinItem],
                         matches: [LibraryPerson], seerr: SeerrOutcome) async {
        let people = PersonLibrary.uniquePeople(details.map(LibraryPerson.init) + matches)
        let canonical = PersonLibrary.preferred(people, russian: russian)
        setLibraryPortrait(canonical?.portrait ?? people.lazy.compactMap(\.portrait).first)
        let names = (canonical?.names ?? []) + people.flatMap(\.names) + (seerr.detail?.names ?? [])
        await resolveHeading(names: names, people: people, catalog: seerr.detail)
        guard !Task.isCancelled else { return }
        library = titles
        readFavorites(details)
        errorMessage = nil
        let item = details.first { $0.id == canonical?.id } ?? details.first
        let otherOverviews = russian ? details.filter { $0.id != item?.id }.map(\.overview) : []
        publishBiography([seerr.detail?.biography, item?.overview] + otherOverviews)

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
        profile?.jellyfinPersonID = canonical?.id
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
                async let detail = mediaService.personDetail(tmdbID: id, language: russian ? "ru" : nil)
                async let credits = mediaService.personCredits(tmdbID: id)
                let person = try await detail
                guard person.id == id else { continue }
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
                acceptSeerrPerson(person)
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
                acceptSeerrPerson(person)
                return .loaded(person, try? await mediaService.personCredits(tmdbID: person.id))
            }
        }
        return .unavailable(firstError.map { ErrorText.user(for: $0) } ?? String(
            localized: "person.noTmdbID",
            defaultValue: "This person could not be matched to TMDB, so there is no filmography to show."
        ), silent: false)
    }

    private func acceptSeerrPerson(_ person: SeerrPersonDetail) {
        resolvedTMDBID = person.id
        if russian { publishBiography([person.biography]) }
    }

    /// A Jellyfin IMDb value can be copied from a second person. Confirm its owner through Seerr
    /// before trusting a disagreeing TMDB profile that matches the selected person's name.
    private func imdbBelongsToAnotherPerson(_ imdbID: String, local: LibraryPerson,
                                           directory: PersonDirectory?) async -> Bool {
        let candidates = directory?.candidates(ids: local.identity, names: []) ?? []
        for candidate in candidates where candidate.identity.imdbID == imdbID && !Task.isCancelled {
            guard let tmdbID = candidate.identity.tmdbID, tmdbID != local.identity.tmdbID,
                  !PersonName.namesMatch(candidate.names, local.names),
                  let person = try? await mediaService.personDetail(tmdbID: tmdbID, language: nil),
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

    private func loadDirectTitles(personID: String?) async -> PersonLibraryResults {
        guard let userID, let personID else { return .empty }
        let titles = await PersonLibrary.load(itemService: itemService, userID: userID, personIDs: [personID]) {
            [weak self] type, items in
            guard let self, !Task.isCancelled else { return }
            if type == .movie { library.movies = items }
            if type == .series { library.series = items }
        }
        if !Task.isCancelled { library = titles }
        return titles
    }

    private func loadLibrary(personIDs: [String]) async -> PersonLibraryResults {
        guard let userID else { return .empty }
        return await PersonLibrary.load(itemService: itemService, userID: userID, personIDs: personIDs)
    }

    private func loadLibraryPerson(personID: String?) async -> JellyfinItem? {
        guard let userID, let personID,
              let item = try? await itemService.getItemDetail(userID: userID, itemID: personID),
              item.id == personID, item.type == .person else { return nil }
        return item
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
