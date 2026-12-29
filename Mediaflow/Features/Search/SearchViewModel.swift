import Foundation
import Observation

enum SearchResultsTab: String, CaseIterable {
    case library, requests

    func swiping(horizontal: CGFloat, vertical: CGFloat, rightToLeft: Bool) -> Self {
        guard abs(horizontal) >= 44, abs(horizontal) > abs(vertical) * 1.5 else { return self }
        return (horizontal < 0) != rightToLeft ? .requests : .library
    }
}

/// Sections shared by both search tabs. Keep partial matches in catalog order
/// and put a full match first both within its row and on the page.
struct SearchSections {
    enum Section: Hashable { case titles, people, studios, services }

    private(set) var order: [Section] = [.titles]
    private(set) var people: [PersonSearchHit] = []
    private(set) var studios: [CatalogProvider] = []
    private(set) var services: [CatalogProvider] = []
    private(set) var hasExactPerson = false
    var hasOtherResults: Bool { order.count > 1 }

    init(query: String = "") {
        let term = Self.providerKey(query)
        guard term.count >= 2 else { return }
        for section in [Section.studios, .services] {
            let isStudio = section == .studios
            var exact: [CatalogProvider] = []
            var partial: [CatalogProvider] = []
            for provider in isStudio ? CatalogProviders.studios : CatalogProviders.networks {
                let aliases = isStudio ? provider.jellyfinStudioNames : []
                let names = ([provider.name] + aliases + provider.searchAliases).map(Self.providerKey)
                if names.contains(term) { exact.append(provider) }
                else if names.contains(where: { $0.contains(term) }) { partial.append(provider) }
            }
            guard !exact.isEmpty || !partial.isEmpty else { continue }
            if isStudio { studios = exact + partial } else { services = exact + partial }
            if exact.isEmpty { order.append(section) }
            else { order.insert(section, at: order.firstIndex(of: .titles) ?? 0) }
        }
    }

    /// Keep "+" significant so Disney and Disney+ lead to different destinations.
    private static func providerKey(_ text: String) -> String {
        PersonLibrary.normalized(text)
            .replacingOccurrences(of: " plus", with: "+")
            .filter { $0.isLetter || $0.isNumber || $0 == "+" }
    }

    mutating func setPeople(_ hits: [PersonSearchHit], query: String) {
        let key = PersonName.key(query)
        var exact: [PersonSearchHit] = []
        var others: [PersonSearchHit] = []
        for hit in hits {
            let names = hit.people.flatMap(\.names) + (hit.catalog.map { [$0.name] } ?? [])
            if !key.isEmpty && names.contains(where: { PersonName.key($0) == key }) {
                exact.append(hit)
            } else {
                others.append(hit)
            }
        }
        people = exact + others
        hasExactPerson = !exact.isEmpty
        order.removeAll { $0 == .people }
        if !people.isEmpty {
            let grid = order.firstIndex(of: .titles) ?? 0
            order.insert(.people, at: hasExactPerson ? 0 : grid + 1)
        }
    }
}

@MainActor
@Observable
final class SearchViewModel {
    var query: String = ""
    var selectedResultsTab: SearchResultsTab?
    var jellyfinResults: [JellyfinItem] = []
    var seerrResults: [SeerrMedia] = []
    private(set) var sections = SearchSections()
    var peopleResults: [PersonSearchHit] { sections.people }
    private var waitingForResults = false
    private var waitingForCatalog = false
    var isSearching: Bool {
        waitingForResults || (selectedResultsTab == .requests && waitingForCatalog)
    }
    var errorMessage: String?

    /// `var` so SearchView can flip nil→service when Seerr connects after the search tab is already open; otherwise a cold-start tap pins the catalog half at nil for the session.
    var seerrSearchService: SeerrSearchServiceProtocol?
    /// Servers a search runs against, active first; one unless servers are combined (upstream #85).
    var sources: [SearchSource]
    /// How long a secondary server gets before a search leaves it out.
    var secondaryDeadline: Duration = .seconds(4)
    private var searchTask: Task<Void, Never>?
    var openSharedTitle: ((SharedTitleLink) -> Void)?

    /// Monotonic in-flight search ID; only the run still matching `currentSearchID` may publish. `Task.isCancelled` alone is insufficient since network helpers swallow cancellation into `[]`, which would wipe a newer search's results.
    private var currentSearchID: UInt64 = 0

    init(
        itemService: JellyfinItemServiceProtocol,
        seerrSearchService: SeerrSearchServiceProtocol?,
        userID: String,
        sources: [SearchSource]? = nil
    ) {
        self.seerrSearchService = seerrSearchService
        self.sources = sources ?? [SearchSource(serverID: "", userID: userID, itemService: itemService, isActive: true)]
    }

    /// Debounced search; cancels the prior task so fast typing only runs the final query (saves bandwidth, avoids out-of-order results).
    func scheduleSearch() {
        searchTask?.cancel()
        waitingForCatalog = false

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = SharedTitleLink.pasted(trimmed)
        let isAddress = trimmed.contains("://")
        guard trimmed.count >= 2, !isAddress else {
            // Bump the ID so in-flight tasks can't write; the cleared state owns the newest "search".
            currentSearchID &+= 1
            jellyfinResults = []
            seerrResults = []
            sections = SearchSections()
            selectedResultsTab = nil
            waitingForResults = false
            errorMessage = nil
            if let link, let openSharedTitle {
                query = ""
                openSharedTitle(link)
            } else if isAddress {
                errorMessage = String(localized: "share.title.invalid")
            }
            return
        }

        currentSearchID &+= 1
        let id = currentSearchID
        waitingForResults = true
        errorMessage = nil

        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            await self.runSearch(query: trimmed, id: id)
        }
    }

    private func runSearch(query: String, id: UInt64) async {
        guard id == currentSearchID, !Task.isCancelled else { return }
        sections = SearchSections(query: query)
        jellyfinResults = []
        seerrResults = []
        async let jfTask = searchJellyfin(query: query)
        async let seerrTask = searchSeerr(query: query)
        let source = sources.first(where: \.isActive)
        async let localPeople = searchPeople(query: query, source: source)
        async let cachedDirectory = lookupPeopleDirectory(source: source, refresh: false)

        let jfResult = await jfTask
        guard id == currentSearchID, !Task.isCancelled else { return }
        let jfItems = jfResult.items
        jellyfinResults = jfItems
        waitingForCatalog = seerrSearchService != nil
        if !jfItems.isEmpty { waitingForResults = false }

        let seerrResult = await seerrTask
        guard id == currentSearchID, !Task.isCancelled else { return }
        waitingForCatalog = false
        seerrResults = Self.requestableResults(seerrResult.media, matching: jfItems)
        if !seerrResults.isEmpty { waitingForResults = false }
        let people = await localPeople
        let directory = await cachedDirectory
        guard id == currentSearchID, !Task.isCancelled else { return }
        let local = people + (directory?.search(query, limit: PersonLibrary.personCandidateLimit) ?? [])
        sections.setPeople(PersonSearchHit.merge(local: local, catalog: seerrResult.people, directory: directory),
                           query: query)
        waitingForResults = false

        // Connection failure vs "no results": Jellyfin is the primary signal; only its error + every list empty means network problem. Seerr alone can't trigger this (may be intentionally disconnected).
        if jfResult.error != nil && jellyfinResults.isEmpty && seerrResults.isEmpty && !sections.hasOtherResults {
            errorMessage = String(
                localized: "search.error.connection",
                defaultValue: "Couldn't reach your server. Check the connection and try again."
            )
        }

        guard directory?.isFresh != true, sections.hasExactPerson,
              let refreshed = await lookupPeopleDirectory(source: source, refresh: true),
              id == currentSearchID, !Task.isCancelled else { return }
        let updated = people + refreshed.search(query, limit: PersonLibrary.personCandidateLimit)
        sections.setPeople(PersonSearchHit.merge(local: updated, catalog: seerrResult.people, directory: refreshed),
                           query: query)
    }

    private func searchPeople(query: String, source: SearchSource?) async -> [LibraryPerson] {
        guard let source else { return [] }
        let people = (try? await source.itemService.searchPersons(userID: source.userID, name: query,
                                                                  limit: PersonLibrary.personCandidateLimit)) ?? []
        return people.map(LibraryPerson.init)
    }

    private func lookupPeopleDirectory(source: SearchSource?, refresh: Bool) async -> PersonDirectory? {
        guard let source else { return nil }
        return await source.itemService.peopleDirectory(userID: source.userID, serverID: source.serverID, refresh: refresh)
    }

    private struct ServiceResult<T> {
        let items: [T]
        let error: Error?
    }

    private func searchJellyfin(query: String) async -> ServiceResult<JellyfinItem> {
        // Participants can change while a combined search awaits its other servers.
        // Keep the result indices paired with the sources that issued each request.
        let sources = self.sources
        guard let first = sources.first else {
            return ServiceResult(items: [], error: URLError(.notConnectedToInternet))
        }
        let q = ItemQuery(
            includeItemTypes: [.movie, .series],
            sortBy: "SortName",
            sortOrder: "Ascending",
            limit: 30,
            searchTerm: query,
            fields: JellyfinEndpoint.homeRowFields
        )
        guard sources.count > 1 else {
            do {
                let resp = try await first.itemService.getCollectionItems(userID: first.userID, query: q)
                return ServiceResult(items: resp.items, error: nil)
            } catch {
                return ServiceResult(items: [], error: error)
            }
        }
        // Every server at once; a secondary that fails or misses the deadline is left out quietly,
        // only the active server's failure counts as "couldn't reach your server" (upstream #85).
        let deadline = secondaryDeadline
        var outcomes: [Int: Result<[JellyfinItem], Error>?] = [:]
        await withTaskGroup(of: (Int, Result<[JellyfinItem], Error>?).self) { group in
            for (index, source) in sources.enumerated() {
                let run: @MainActor @Sendable () async -> Result<[JellyfinItem], Error> = {
                    do { return .success(try await source.itemService.getCollectionItems(userID: source.userID, query: q).items) }
                    catch { return .failure(error) }
                }
                let isActive = source.isActive
                group.addTask {
                    (index, isActive ? await run() : await Deadline.race(deadline) { await run() })
                }
            }
            for await (index, result) in group { outcomes[index] = result }
        }
        var answered: [[JellyfinItem]] = []
        var activeError: Error?
        for (index, source) in sources.enumerated() {
            switch outcomes[index] ?? nil {
            case .success(let items)?:
                answered.append(items.map { item in
                    var stamped = item
                    if stamped.serverID == nil { stamped.serverID = source.serverID }
                    return stamped
                })
            case .failure(let error)?:
                if source.isActive { activeError = error }
            case nil:
                break
            }
        }
        let merged = HomeMerger.merge(answered, type: .allMovies, mergedContinueWatching: false)
        return ServiceResult(items: Array(merged.prefix(30)), error: answered.isEmpty ? activeError : nil)
    }

    /// Two lists rather than one `ServiceResult`: the same response feeds the catalog row and the people row.
    private struct SeerrSearchOutcome {
        let media: [SeerrMedia]
        let people: [SeerrPersonSearchResult]
        static let none = SeerrSearchOutcome(media: [], people: [])
    }

    private func searchSeerr(query: String) async -> SeerrSearchOutcome {
        guard let service = seerrSearchService else { return .none }
        do {
            let result = try await service.search(query: query, page: 1)
            return SeerrSearchOutcome(media: result.media, people: result.people)
        } catch {
            return .none
        }
    }

    func resultsTab(hasLibrary: Bool, hasRequests: Bool, offersRequests: Bool) -> SearchResultsTab {
        guard offersRequests else { return .library }
        return selectedResultsTab ?? (!hasLibrary && hasRequests ? .requests : .library)
    }

    static func requestableResults(_ catalog: [SeerrMedia], matching library: [JellyfinItem]) -> [SeerrMedia] {
        // A pending or approved request still belongs in search until the title reaches the library.
        // The detail page handles what can be requested for that title.
        SeerrLibraryDedupe.removing(SeerrLibraryDedupe.droppingAvailable(catalog), matching: library)
    }
}
