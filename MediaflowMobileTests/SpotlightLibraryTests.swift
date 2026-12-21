import CoreSpotlight
import Foundation
import Testing
import UIKit
@testable import Mediaflow

@MainActor
struct SpotlightLibraryTests {
    private let profile = ProfileRef(serverID: String(repeating: "a", count: 32), userID: "viewer")
    private let movieID = String(repeating: "b", count: 32)
    private let seriesID = String(repeating: "c", count: 32)

    private func user(policy: [String: Any] = ["EnableAllFolders": true]) throws -> JellyfinUser {
        let data = try JSONSerialization.data(withJSONObject: [
            "Id": profile.userID, "ServerId": profile.serverID, "Name": "Viewer", "Policy": policy
        ])
        return try JSONDecoder().decode(JellyfinUser.self, from: data)
    }

    private func item(_ id: String, type: String = "Movie", provider: String = "157336",
                      name: String = "Интерстеллар", original: String = "Interstellar",
                      tag: String = "image", people: [[String: Any]] = []) throws -> JellyfinItem {
        let data = try JSONSerialization.data(withJSONObject: [
            "Id": id, "Name": name, "Type": type, "OriginalTitle": original,
            "ProductionYear": 2014, "CommunityRating": 8.6, "ProviderIds": ["Tmdb": provider],
            "Overview": "Private description", "ImageTags": ["Primary": tag], "Genres": ["Drama", "Action"], "People": people
        ])
        return try JSONDecoder().decode(JellyfinItem.self, from: data)
    }

    @Test func bilingualResultAndExactRoute() async throws {
        let owner = UUID(), source = UUID()
        var catalog = SpotlightCatalog()
        try await catalog.collect(owner: owner, source: source) { query in
            #expect(query.includeItemTypes == [.movie, .series])
            #expect(query.enableUserData == false && query.enableImages == true)
            let endpoint = JellyfinEndpoint.items(userID: profile.userID, query: query)
            #expect(endpoint.path == "/Items")
            #expect(endpoint.queryItems?.contains(URLQueryItem(name: "UserId", value: profile.userID)) == true)
            #expect(endpoint.queryItems?.contains(URLQueryItem(name: "Recursive", value: "true")) == true)
            #expect(endpoint.queryItems?.contains(URLQueryItem(name: "EnableImageTypes", value: "Primary")) == true)
            #expect(query.imageTypes == nil)
            #expect(query.bypassesResponseCache && query.fields.contains("OriginalTitle"))
            #expect(query.fields.contains("People") && query.fields.contains("Genres"))
            return try .init(items: [item(movieID)], total: 1)
        }
        let entry = try #require(catalog.entries.values.first)
        let result = entry.searchableItem(domain: "test")
        let attrs = result.attributeSet
        #expect(attrs.title == "Интерстеллар (2014)")
        #expect(attrs.displayName == attrs.title)
        let genre = try #require(entry.genre)
        #expect(genre == GenreFilter.displayName("Drama"))
        let type = String(localized: "catalog.mobile.movie")
        #expect(attrs.contentDescription?.hasPrefix("\(type) — \(genre) · ★ 8") == true)
        let keywords = try #require(attrs.keywords)
        #expect(keywords.first == "Интерстеллар" && keywords.contains("интерс"))
        #expect(entry.hasOriginal)
        let alternate = entry.searchableItem(domain: "test", original: true)
        #expect(alternate.attributeSet.displayName == "Interstellar (2014)")
        #expect(alternate.attributeSet.keywords?.contains("interst") == true)
        #expect(alternate.uniqueIdentifier != result.uniqueIdentifier)
        #expect(SpotlightRoute(identifier: alternate.uniqueIdentifier) == entry.route)
        #expect(entry.posterTag == "image")
        #expect(attrs.alternateNames == nil)
        #expect(attrs.thumbnailData == nil && attrs.thumbnailURL == nil && attrs.contentURL == nil)
        #expect(attrs.contentDescription?.contains("Private") == false)
        let activity = NSUserActivity(activityType: CSSearchableItemActionType)
        activity.userInfo = [CSSearchableItemActivityIdentifier: result.uniqueIdentifier]
        let route = try #require(SpotlightRoute(activity: activity))
        #expect(route == SpotlightRoute(owner: owner, source: source, kind: .movie, itemID: movieID))
        #expect(SpotlightRoute(identifier: result.uniqueIdentifier + ".play") == nil)
        #expect(SpotlightRoute(identifier: result.uniqueIdentifier.replacingOccurrences(of: ".movie.", with: ".episode.")) == nil)
    }

    @Test func wholeLibraryKeepsNamesakesButNotEpisodesOrCopies() async throws {
        let owner = UUID()
        var catalog = SpotlightCatalog()
        var starts: [Int] = []
        let series = try item(seriesID, type: "Series")
        let movie = try item(movieID)
        let namesake = try item(String(repeating: "d", count: 32), provider: "42")
        let episode = try item(String(repeating: "e", count: 32), type: "Episode")
        try await catalog.collect(owner: owner, source: owner) { query in
            starts.append(try #require(query.startIndex))
            let items = query.startIndex == 0 ? [series, movie] : [namesake, episode]
            return .init(items: items, total: 4)
        }
        let other = UUID()
        try await catalog.collect(owner: owner, source: other) { _ in
            return .init(items: [movie], total: 1)
        }
        #expect(starts == [0, 2])
        #expect(catalog.entries.count == 3)
        #expect(catalog.entries.values.allSatisfy { $0.route.source == owner })
        #expect(catalog.entries.values.contains { $0.route.kind == .series && $0.route.itemID == seriesID })
    }

    @Test func missingProviderIDsAndMissingArtworkKeepDistinctResults() async throws {
        let owner = UUID()
        var catalog = SpotlightCatalog()
        try await catalog.collect(owner: owner, source: owner) { _ in
            try .init(items: [
                item(movieID, provider: "0", name: "Дюна", original: "Dune", tag: ""),
                item(seriesID, provider: "0", name: "Дюнкерк", original: "Dunkirk")
            ], total: 2)
        }
        #expect(catalog.entries.count == 2)
        #expect(catalog.entries.values.allSatisfy {
            $0.searchableItem(domain: "test").attributeSet.keywords?.contains("дюн") == true
        })
    }

    @Test func partialWordsInBothLanguagesAreBounded() {
        let names = ["Очень странные дела", "Stranger Things"]
        let keywords = SpotlightCatalog.Entry.keywords(for: names)
        #expect(keywords.contains("стран") && keywords.contains("дел"))
        #expect(keywords.contains("stran") && keywords.contains("thin"))
        #expect(!keywords.contains("ст") && !keywords.contains("hing"))
        let long = String(repeating: "абвгдеёжзийклмн", count: 40)
        let bounded = SpotlightCatalog.Entry.keywords(for: ["Ёлки \(long) \(long)", "One day"])
        #expect(bounded.contains("елк") && bounded.contains("day"))
        #expect(bounded.count <= 50 && Set(bounded).count == bounded.count)
    }

    private let actorID = String(repeating: "d", count: 32)
    private var credit: [String: String] {
        ["Name": "Мэтт Деймон", "Id": actorID, "Type": "Actor", "PrimaryImageTag": "photo"]
    }

    @Test func castIsScopedToVisibleCreditsAndKeepsNamesakes() async throws {
        let owner = UUID(), source = UUID()
        var catalog = SpotlightCatalog()
        let directory = PersonDirectory(.init(fetchedAt: .now, people: [
            LibraryPerson(try item(actorID, type: "Person", name: "Мэтт Деймон", original: "Matt Damon")),
            LibraryPerson(try item(String(repeating: "1", count: 32), type: "Person", name: "Private", original: "Private"))
        ]))
        let namesake = ["Name": "Мэтт Деймон", "Id": String(repeating: "e", count: 32), "Type": "GuestStar"]
        let director = ["Name": "Private", "Id": String(repeating: "f", count: 32), "Type": "Director"]
        try await catalog.collect(owner: owner, source: source, directory: directory) { _ in
            .init(items: try [item(movieID, people: [credit, director, namesake]),
                              item(seriesID, type: "Series", people: [credit])], total: 2)
        }
        let people = catalog.entries.values.filter { $0.route.kind == .person }
        #expect(people.count == 2 && catalog.entries.count == 4)
        let actor = try #require(people.first { $0.route.itemID == actorID })
        let result = actor.searchableItem(domain: "test")
        #expect(actor.posterTag == "photo" && actor.genre == nil && actor.year == nil && !actor.hasOriginal)
        #expect(actor.names == ["Мэтт Деймон", "Matt Damon"])
        #expect(result.attributeSet.keywords?.contains("дейм") == true)
        #expect(result.attributeSet.keywords?.contains("damo") == true)
        #expect(result.attributeSet.contentDescription == String(localized: "settings.spotlight.actor"))
        #expect(SpotlightRoute(identifier: result.uniqueIdentifier) == SpotlightRoute(owner: owner, source: source,
                                                                                   kind: .person, itemID: actorID))
        #expect(SpotlightRoute(identifier: "original." + result.uniqueIdentifier) == nil)
    }

    private struct CastSource: MovieCatalogQuerying {
        let title: JellyfinItem
        let id: String
        var next: JellyfinItem? = nil
        func getCollectionItems(userID: String, query: ItemQuery) async throws -> JellyfinItemsResponse {
            #expect(query.personIDs == [id] && query.includeItemTypes == [.movie, .series])
            #expect(query.bypassesResponseCache && query.fields == "People")
            #expect(query.enableUserData == false && query.enableImages == false)
            if let next, query.startIndex == 1 {
                #expect(query.limit == 30)
                return .init(items: [next], totalRecordCount: 2)
            }
            #expect(query.startIndex == 0 && query.limit == 1)
            return .init(items: [title], totalRecordCount: next == nil ? 1 : 2)
        }
        func findByProviderIDs(userID: String, tmdbID: Int?, tvdbID: Int?, imdbID: String?,
                               includeItemTypes: [ItemType], searchTerm: String?) async throws -> JellyfinItem? {
            Issue.record("Unexpected provider fallback")
            return nil
        }
    }

    @Test func openingActorRequiresCurrentCreditFromExactServer() async throws {
        let source = SharedTitleResolver.Source(profile: profile, items: CastSource(title: try item(movieID, people: [credit]),
                                                                                   id: actorID), isCurrent: { true })
        let match = try await SpotlightCatalog.resolveActor(actorID, in: source)
        #expect(match?.item.type == .person && match?.item.serverID == profile.serverID)
        #expect(match?.item.id == actorID && match?.item.name == "Мэтт Деймон")
        #expect(match?.item.imageTags?.primary == "photo")
        let directed = try item(movieID, people: [["Name": "Director", "Type": "Director", "Id": actorID]])
        let later = CastSource(title: directed, id: actorID, next: try item(seriesID, type: "Series", people: [credit]))
        let acting = try await SpotlightCatalog.resolveActor(actorID, in: .init(profile: profile, items: later, isCurrent: { true }))
        #expect(acting?.item.id == actorID && acting?.item.name == "Мэтт Деймон")
        let former = SharedTitleResolver.Source(profile: profile, items: CastSource(title: try item(movieID), id: actorID),
                                                 isCurrent: { true })
        let absent = try await SpotlightCatalog.resolveActor(actorID, in: former)
        #expect(absent == nil)
        let stale = SharedTitleResolver.Source(profile: profile, items: source.items, isCurrent: { false })
        await #expect(throws: CancellationError.self) { try await SpotlightCatalog.resolveActor(actorID, in: stale) }
    }

    @Test func incompletePagesDoNotMasqueradeAsDeletions() async throws {
        let grant = UUID()
        var catalog = SpotlightCatalog()
        let movie = try item(movieID)
        await #expect(throws: SpotlightCatalog.Failure.self) {
            try await catalog.collect(owner: grant, source: grant) { _ in .init(items: [movie], total: 2) }
        }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(SpotlightCatalog.Page.self, from: Data(#"{"Items":[]}"#.utf8))
        }
    }

    @Test func coldLaunchWaitsForProfileAndDiscardsOldRequestOnSwitch() throws {
        let state = AppState()
        let owner = UUID()
        let route = SpotlightRoute(owner: owner, source: owner, kind: .series, itemID: seriesID)
        #expect(state.openDeepLink(.spotlight(route)))
        #expect(state.pendingItemLink == nil)
        let queued = try #require(state.pendingSharedTitle)
        #expect(queued.profile == nil)
        let server = JellyfinServer(id: profile.serverID, name: "Library", internalURL: nil,
                                    externalURL: URL(string: "https://library.test"))
        state.setAuthenticated(server: server, user: try user())
        #expect(state.pendingSharedTitle?.profile == profile)
        #expect(state.pendingSharedTitle?.id == queued.id)
        #expect(!state.openDeepLink(.spotlight(route)))
        let other = JellyfinUser(id: "other", name: "Other", serverID: profile.serverID,
                                 hasPassword: nil, primaryImageTag: nil, policy: nil)
        state.setAuthenticated(server: server, user: other)
        #expect(state.pendingSharedTitle == nil)
    }

    @Test func policyFailsClosedAndScopesFolderPermissions() throws {
        for policy in [[:], ["EnableAllFolders": true, "MaxParentalRating": 10],
                       ["EnableAllFolders": true, "BlockedTags": ["adult"]],
                       ["EnableAllFolders": true, "AllowedTags": ["kids"]],
                       ["EnableAllFolders": true, "BlockUnratedItems": ["Movie"]],
                       ["EnableAllFolders": true, "MaxParentalSubRating": 1],
                       ["EnableAllFolders": true, "AccessSchedules": [["StartHour": 8]]],
                       ["EnableAllFolders": true, "BlockedMediaFolders": ["other"]],
                       ["EnableAllFolders": true, "IsDisabled": true],
                       ["EnableAllFolders": false]] as [[String: Any]] {
            let viewer = try user(policy: policy)
            #expect(viewer.spotlightFolders == nil)
        }
        let limited = try user(policy: ["EnableAllFolders": false, "EnabledFolders": ["b", "a"]])
        #expect(limited.spotlightFolders == ["a", "b"])
    }

    @MainActor private final class FakeIndex: SpotlightIndexing {
        var visible = Set<String>()
        var stored: [String: SpotlightCatalog.Record] = [:]
        var posters = Set<String>()
        var clears = 0
        var removed: [String] = []
        var batches: [Int] = []
        var onWrite: (() -> Void)?
        var failsCleanup = false

        @MainActor func records() async throws -> [String: SpotlightCatalog.Record] { stored }

        func expire(_ key: String, after seconds: TimeInterval) {
            guard let row = stored[key] else { return }
            stored[key] = .init(version: row.version, expiration: Date().addingTimeInterval(seconds),
                                hasOriginal: row.hasOriginal)
        }

        @MainActor func clear() async throws {
            if failsCleanup { throw APIError.timeout }
            clears += 1
            stored.removeAll()
            posters.removeAll()
            visible.removeAll()
        }

        @MainActor func remove(_ identifiers: [String]) async throws {
            removed += identifiers
            for id in identifiers { stored[id] = nil }
            posters.subtract(identifiers)
            visible.subtract(identifiers)
        }

        @MainActor func write(_ entries: [SpotlightCatalog.Entry]) async throws {
            batches.append(entries.count)
            onWrite?()
            await Task.yield()
            for entry in entries {
                let id = entry.route.identifier
                if entry.isUpdate && stored[id] == nil { continue }
                let expiration = entry.isUpdate ? stored[id]?.expiration : nil
                stored[id] = .init(version: entry.version, expiration: expiration ?? Date().addingTimeInterval(3 * 86400),
                                   hasOriginal: entry.hasOriginal)
                if entry.thumbnail != nil { posters.insert(id) }
                else if !entry.keepPoster { posters.remove(id) }
                visible.insert(id)
            }
        }
    }

    private func withLibrary(_ body: (SpotlightLibrary, FakeIndex, UserDefaults) async throws -> Void) async throws {
        let suite = "SpotlightTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let index = FakeIndex()
        let library = SpotlightLibrary(defaults: defaults, index: index)
        #expect(library.grants.isEmpty)
        library.enable(profile, user: try user())
        try await body(library, index, defaults)
    }

    private func source(_ library: SpotlightLibrary, items: [JellyfinItem], viewer: JellyfinUser? = nil) throws -> SpotlightLibrary.Source {
        let grant = try #require(library.grants[profile.id])
        let identity = try viewer ?? user()
        return .init(profile: profile, grant: grant, isCurrent: { true }, user: { identity }, page: { query in
            let page = items.dropFirst(query.startIndex ?? 0).prefix(query.limit ?? items.count)
            return .init(items: Array(page), total: items.count)
        })
    }

    private func delta(_ items: [JellyfinItem], revision: String, baseline: String? = nil,
                       offset: Int = 0, total: Int, changes: Int, removed: [String] = []) -> SpotlightServer.Page {
        .init(schema: 1, serverId: profile.serverID, userId: profile.userID, revision: revision,
              baseline: baseline, offset: offset, total: total, changeCount: changes, items: items, removed: removed)
    }

    private func batch(_ ids: [String], jpeg: Data) -> Data {
        var wire = Data("MFS1".utf8)
        for id in ids {
            wire.append(contentsOf: id.utf8)
            withUnsafeBytes(of: UInt32(jpeg.count).bigEndian) { wire.append(contentsOf: $0) }
            wire.append(jpeg)
        }
        return wire
    }

    @Test func firstRefreshEstimatesOnlyPreparationAndSmoothsLargeUpdates() {
        var shown = 3.0
        for _ in 0..<120 {
            let next = SpotlightProgress.step(shown, completed: 3, estimateLimit: 28)
            #expect(next > shown && next < 28)
            shown = next
        }
        #expect(shown > 10)
        // A first large page, a restart via Jellyfin, then publication.
        for target in [60, 3, 83, 99, 100] {
            for _ in 0..<90 {
                let next = SpotlightProgress.step(shown, completed: target, estimateLimit: 28)
                #expect(next >= shown && next - shown <= 2.001)
                if target < 100 { #expect(next <= 99) }
                shown = next
            }
            #expect(shown == Double(max(60, target)))
        }
    }

    @Test func incrementalCatalogRestoresAfterLaunchAndDeletesLastCredit() async throws {
        try await withLibrary { initial, index, defaults in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let snapshots = SpotlightSnapshots(directory: folder)
            defer { try? FileManager.default.removeItem(at: folder) }
            let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
            let one = try item(movieID, people: [credit])
            let two = try item(seriesID, type: "Series")
            var input = try source(initial, items: [])
            let jpeg = try await testPoster()
            var requests = 0, sizes: [Int] = [], progress: [Int] = []
            let app = SpotlightLibrary(defaults: defaults, index: index, snapshots: snapshots)
            input.plugin = SpotlightServer(supported: { true }, page: { query in
                requests += 1
                #expect(query.path == "/Mediaflow/v1/spotlight" && !query.followsRedirects)
                switch requests {
                case 1:
                    #expect(query.since == nil && query.offset == 0 && query.revision == nil)
                    progress.append(app.progress)
                    return delta([one], revision: a, total: 2, changes: 2)
                case 2:
                    #expect(query.offset == 1 && query.revision == a)
                    progress.append(app.progress)
                    return delta([two], revision: a, offset: 1, total: 2, changes: 2)
                case 3:
                    #expect(query.since == a && query.offset == 0)
                    var page = delta([], revision: a, baseline: a, total: 2, changes: 0)
                    page.pluginVersion = "0.6.12.0"
                    return page
                default:
                    #expect(query.since == a)
                    return delta([], revision: b, baseline: a, total: 1, changes: 1, removed: [movieID])
                }
            }, pictures: { request in
                #expect(request.revision == a && request.ids.count <= 24 && !request.followsRedirects)
                sizes.append(request.ids.count)
                return batch(request.ids, jpeg: jpeg)
            })
            input.poster = { _ in Issue.record("Unexpected single image request"); return nil }
            await app.synchronize([input])?.value
            #expect(progress.count == 2 && progress[0] < progress[1] && progress[1] < 100)
            #expect(app.status == .ready(3) && app.progress == 100 && sizes == [3])
            #expect(app.indexSources.first?.provider == .plugin(version: "0.6.10.0+"))
            #expect(app.statistics?.photos == 1 && app.statistics?.posters == 2)
            let before = index.batches
            let relaunched = SpotlightLibrary(defaults: defaults, index: index, snapshots: snapshots)
            await relaunched.synchronize([input])?.value
            #expect(relaunched.indexSources.first?.provider == .plugin(version: "0.6.12.0"))
            var expected = app.statistics
            expected?.avoidedDownloads = 3
            #expect(relaunched.statistics == expected && index.batches == before && sizes == [3])
            await relaunched.synchronize([input], reason: .scheduled)?.value
            #expect(relaunched.statistics?.series == 1 && relaunched.statistics?.actors == 0)
            #expect(requests == 4 && index.visible.count == 1 && index.removed.count == 2 && sizes == [3])
            let current = await snapshots.read(input.grant.id)
            #expect(current?.revision == b && current?.items.count == 1)
            relaunched.disable(profile)
            await relaunched.synchronize([])?.value
            #expect(relaunched.indexSources.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: folder.path) && index.visible.isEmpty)
        }
    }

    @Test func unstableFirstPageRetriesOnceBeforeFallingBack() async throws {
        let title = try item(movieID, tag: "")
        for recovers in [true, false] {
            try await withLibrary { library, _, _ in
                var input = try source(library, items: [title])
                var attempts = 0
                input.plugin = SpotlightServer(supported: { true }, page: { query in
                    attempts += 1
                    #expect(query.offset == 0 && query.revision == nil)
                    if !recovers || attempts == 1 { throw APIError.httpError(statusCode: 409, data: nil) }
                    var page = delta([title], revision: String(repeating: "a", count: 64), total: 1, changes: 1)
                    page.pluginVersion = "0.6.12.0"
                    return page
                }, pictures: { _ in Issue.record("No images expected"); return Data() })
                await library.synchronize([input])?.value
                let expected: SpotlightLibrary.IndexSource.Provider = recovers ? .plugin(version: "0.6.12.0") : .jellyfin
                #expect(library.indexSources.first?.provider == expected)
                #expect(attempts == 2 && library.status == .ready(1))
            }
        }
    }

    @Test func pluginBatchesAreBoundedAndOnlyMissingImagesUseJellyfin() async throws {
        try await withLibrary { library, index, _ in
            let titles = try (1...51).map { try item(String(format: "%032x", $0), provider: String($0)) }
            let revision = String(repeating: "0", count: 64)
            let jpeg = try await testPoster()
            var input = try source(library, items: [])
            var counts: [Int] = [], individual = 0
            input.plugin = SpotlightServer(supported: { true }, page: { _ in
                delta(titles, revision: revision, total: 51, changes: 51)
            }, pictures: { request in
                counts.append(request.ids.count)
                return request.ids.reduce(into: Data("MFS1".utf8)) { data, id in
                    let frame = batch([id], jpeg: id == titles[1].id ? Data() : jpeg)
                    data.append(frame.dropFirst(4))
                }
            }, cached: { request in request.itemID == titles[0].id ? jpeg : nil })
            input.poster = { request in
                individual += 1
                #expect(request.itemID == titles[1].id)
                return jpeg
            }
            await library.synchronize([input])?.value
            #expect(counts.count == 3 && counts.max() == 24 && counts.reduce(0,+) == 50)
            #expect(individual == 1 && index.posters.count == 51 && library.statistics?.posters == 51)
            #expect(library.statistics?.avoidedDownloads == 1)
        }
    }

    @Test func negotiatedImageLimitIsCappedAndRetriesTheSameIDsAfterRejection() async throws {
        let titles = try (1...100).map { try item(String(format: "%032x", $0), provider: String($0)) }
        let jpeg = try await testPoster()
        for rejected in [false, true] {
            try await withLibrary { library, index, _ in
                var input = try source(library, items: [])
                var counts: [Int] = []
                input.plugin = SpotlightServer(supported: { true }, page: { _ in
                    #expect(library.indexSources.first?.provider == .plugin(version: nil))
                    var page = delta(titles, revision: String(repeating: "e", count: 64), total: 100, changes: 100)
                    page.groupedCast = true
                    page.pluginVersion = "invalid\nversion"
                    #expect(page.displayVersion == "0.6.11.0+")
                    page.pluginVersion = "0.6.12.0"
                    page.imageBatchLimit = rejected ? 96 : 5000
                    return page
                }, pictures: { request in
                    counts.append(request.ids.count)
                    if rejected && request.ids.count > 24 { throw APIError.httpError(statusCode: 413, data: nil) }
                    return batch(request.ids, jpeg: jpeg)
                })
                await library.synchronize([input])?.value
                #expect(library.indexSources.first?.provider == .plugin(version: "0.6.12.0"))
                #expect(counts == (rejected ? [96, 24, 24, 24, 24, 4] : [96, 4]))
                #expect(index.posters.count == 100 && library.statistics?.posters == 100)
            }
        }
    }

    @Test func serverAliasesRequireAppEvidenceAndUseOnePhotoAcrossPages() async throws {
        try await withLibrary { initial, index, defaults in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let cache = SpotlightSnapshots(directory: folder)
            let app = SpotlightLibrary(defaults: defaults, index: index, snapshots: cache)
            let other = String(repeating: "e", count: 32), stranger = String(repeating: "f", count: 32)
            func actor(_ id: String, _ name: String, _ tmdb: String, _ birth: String) -> [String: Any] {
                ["Id": id, "Name": name, "Type": "Actor", "PrimaryImageTag": "p" + id,
                 "SpotlightIdentity": ["group": actorID, "tmdb": tmdb, "imdb": "nm0262635", "birth": birth]]
            }
            let one = try item(movieID, tag: "", people: [actor(other, "Chris Evans", "12", "1981-06-12")])
            let two = try item(seriesID, type: "Series", tag: "", people: [
                actor(actorID, "Крис Эванс", "11", "1981-06-12"),
                actor(stranger, "Крис Эванс", "13", "1981-06-12")
            ])
            let revision = String(repeating: "1", count: 64)
            let jpg = try await testPoster(portrait: true)
            var fetched: [String] = []
            var input = try source(initial, items: [])
            input.plugin = SpotlightServer(supported: { true }, page: { query in
                if query.since != nil { return delta([], revision: revision, baseline: revision, total: 2, changes: 0) }
                return delta([query.offset == 0 ? one : two], revision: revision, offset: query.offset, total: 2, changes: 2)
            }, pictures: { request in
                fetched += request.ids
                return batch(request.ids, jpeg: jpg)
            })
            await app.synchronize([input])?.value
            #expect(app.statistics?.actors == 2 && app.statistics?.mergedActors == 1)
            #expect(app.statistics?.photos == 2 && app.statistics?.avoidedDownloads == 1)
            #expect(fetched.sorted() == [actorID, stranger])
            var catalog = SpotlightCatalog()
            let grant = input.grant.id
            try await catalog.collect(owner: grant, source: grant) { _ in .init(items: [one, two], total: 2) }
            let actorEntry = try #require(catalog.entries.values.first { $0.route.itemID == actorID })
            #expect(actorEntry.names == ["Крис Эванс", "Chris Evans"])
            #expect(actorEntry.searchableItem(domain: "test").attributeSet.keywords?.contains("evan") == true)
            for id in index.posters { index.expire(id, after: 60) }
            let next = SpotlightLibrary(defaults: defaults, index: index, snapshots: cache)
            await next.synchronize([input])?.value
            #expect(fetched.count == 2 && next.statistics?.avoidedDownloads == 3)
            #expect(index.posters.allSatisfy { (index.stored[$0]?.expiration.timeIntervalSinceNow ?? 0) > 86400 })
            #expect(await cache.thumbnail(actorEntry) != nil)
            next.disable(profile)
            await next.synchronize([])?.value
            #expect(await cache.thumbnail(actorEntry) == nil)
        }
    }

    @Test func ordinaryJellyfinRenewsAndPrunesTaggedThumbnails() async throws {
        try await withLibrary { initial, index, defaults in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let cache = SpotlightSnapshots(directory: folder)
            let app = SpotlightLibrary(defaults: defaults, index: index, snapshots: cache)
            var input = try source(initial, items: [item(movieID)])
            let jpeg = try await testPoster()
            var tags: [String] = []
            input.poster = { request in tags.append(request.tag); return jpeg }
            await app.synchronize([input])?.value
            let key = try #require(index.posters.first)
            index.expire(key, after: -1)
            await app.synchronize([input], reason: .scheduled)?.value
            #expect(tags == ["image"] && app.statistics?.avoidedDownloads == 1)
            var changed = try source(initial, items: [item(movieID, tag: "updated")])
            changed.poster = input.poster
            await app.synchronize([changed], reason: .scheduled)?.value
            #expect(tags == ["image", "updated"] && app.statistics?.avoidedDownloads == 0)
            let contents = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("artwork").path)
            #expect(contents.count == 1)
            await app.synchronize([try source(initial, items: [])], reason: .scheduled)?.value
            let left = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("artwork").path)
            #expect(left.isEmpty)
        }
    }

    @Test func ordinaryDirectoryCannotOverrideAPluginSplitOrExpandVisibleCredits() async throws {
        let otherID = String(repeating: "e", count: 32)
        let hiddenID = String(repeating: "f", count: 32)
        let directory = PersonDirectory(.init(fetchedAt: .now, people: [
            LibraryPerson(try item(actorID, type: "Person", name: "Мэтт Деймон", original: "Matt Damon", tag: "")),
            LibraryPerson(try item(otherID, type: "Person", name: "Matt Damon", original: "Matt Damon")),
            LibraryPerson(try item(hiddenID, type: "Person", name: "Hidden", original: "Hidden"))
        ]))
        let first = try item(movieID, people: [["Id": actorID, "Type": "Actor", "Name": "Мэтт Деймон"]])
        let second = try item(seriesID, type: "Series", people: [
            ["Id": otherID, "Type": "GuestStar", "Name": "Matt Damon", "PrimaryImageTag": "portrait"]
        ])
        let owner = UUID(), secondary = UUID()
        var catalog = SpotlightCatalog()
        try await catalog.collect(owner: owner, source: owner, directory: directory) { _ in
            .init(items: [first, second], total: 2)
        }
        let people = catalog.entries.values.filter { $0.route.kind == .person }
        #expect(people.count == 1 && people.first?.route.itemID == otherID)
        #expect(people.first?.names == ["Мэтт Деймон", "Matt Damon"])
        #expect(people.first?.duplicatePhotos == 0 && people.first?.mergedActors == 1)
        try await catalog.collect(owner: owner, source: secondary, directory: directory, groupedCast: true) { _ in
            .init(items: [first, second], total: 2)
        }
        let separate = catalog.entries.values.filter { $0.route.kind == .person && $0.route.source == secondary }
        #expect(Set(separate.map(\.route.itemID)) == [actorID, otherID])
        #expect(catalog.entries.values.allSatisfy { !$0.names.contains("Hidden") })
    }

    @Test func pluginAbsenceAndIncompleteDiffUseOnlyWholeJellyfinPages() async throws {
        for mode in ["absent", "missing", "partial", "scope", "revoked"] {
            try await withLibrary { library, index, _ in
                let movie = try item(movieID, tag: "")
                let show = try item(seriesID, type: "Series", tag: "")
                let revision = String(repeating: "f", count: 64)
                var input = try source(library, items: [movie])
                input.plugin = SpotlightServer(supported: { mode != "absent" }, page: { query in
                    #expect(mode != "absent")
                    if mode == "missing" { throw APIError.httpError(statusCode: 404, data: nil) }
                    if mode == "revoked" { throw APIError.httpError(statusCode: 403, data: nil) }
                    if mode == "scope" {
                        return .init(schema: 1, serverId: "other", userId: profile.userID, revision: revision,
                                     baseline: nil, offset: 0, total: 1, changeCount: 1, items: [show], removed: [])
                    }
                    return delta([show], revision: revision, offset: query.offset, total: 2, changes: 2)
                }, pictures: { _ in Issue.record("No batch expected"); return Data() })
                await library.synchronize([input])?.value
                if mode == "scope" || mode == "revoked" {
                    #expect(index.visible.isEmpty && library.statistics == nil)
                    #expect(library.indexSources.isEmpty)
                } else {
                    #expect(library.indexSources.first?.provider == .jellyfin)
                    #expect(library.statistics?.movies == 1 && library.statistics?.series == 0)
                    #expect(index.visible.count == 1 && library.progress == 100)
                }
            }
        }
    }

    @Test func binaryFramesRejectTruncationReorderingAndTrailingBytes() throws {
        let revision = String(repeating: "f", count: 64)
        let request = SpotlightServer.Batch(revision: revision, ids: [movieID, actorID])
        let good = batch(request.ids, jpeg: Data([1, 2]))
        #expect(try request.frames(good).count == 2)
        for bad in [Data(good.dropLast()), batch([actorID, movieID], jpeg: Data()), good + Data([1])] {
            #expect(throws: SpotlightServer.Failure.self) { try request.frames(bad) }
        }
    }

    @Test func largeLibraryBatchesWritesAndRemovesDeletedTitles() async throws {
        try await withLibrary { library, index, defaults in
            let items = try (1...615).map { try item(String(format: "%032x", $0), provider: String($0)) }
            let initial = try source(library, items: items)
            await library.synchronize([initial])?.value
            #expect(index.batches == [150, 150, 150, 150, 15])
            #expect(index.visible.count == 615)
            let smaller = try source(library, items: [items[0]])
            await library.synchronize([smaller], reason: .scheduled)?.value
            #expect(index.removed.count == 614)
            #expect(index.batches.count == 5)
            #expect(index.visible.count == 1)
            let restored = SpotlightLibrary(defaults: defaults, index: index)
            #expect(restored.grants[profile.id] == initial.grant)
            await restored.synchronize([])?.value
            #expect(index.visible.isEmpty)
        }
    }

    @Test func eligibleProfileDefaultsOnAndOptOutSurvivesRestart() async throws {
        let suite = "SpotlightDefault.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let index = FakeIndex()
        let library = SpotlightLibrary(defaults: defaults, index: index)
        library.enableByDefault(profile, user: try user(policy: ["EnableAllFolders": true, "MaxParentalRating": 10]))
        #expect(library.grants.isEmpty)
        library.enableByDefault(profile, user: try user())
        let initial = try source(library, items: [item(movieID, people: [credit])])
        await library.synchronize([initial])?.value
        #expect(index.visible.count == 2)
        library.disable(profile)
        await library.synchronize([])?.value
        #expect(index.visible.isEmpty)
        let next = SpotlightLibrary(defaults: defaults, index: index)
        next.enableByDefault(profile, user: try user())
        #expect(next.grants.isEmpty)
        next.enable(profile, user: try user())
        #expect(next.grants[profile.id]?.id != initial.grant.id)
    }

    @Test func backgroundRequestsNeverBlockTheirOwnIdleCheck() async throws {
        let limiter = AsyncSemaphore(limit: 2, backgroundLimit: 1)
        let background = try await limiter.wait(lane: .background)
        #expect(!limiter.hasInteractiveWork)
        let interactive = try await limiter.wait(lane: .interactive)
        #expect(limiter.hasInteractiveWork)
        limiter.signal(interactive)
        #expect(!limiter.hasInteractiveWork)
        limiter.signal(background)
    }

    @Test func legacyDeviceWithExplicitlyEmptyGrantsStaysOff() throws {
        let suite = "SpotlightDefault.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("{}".utf8), forKey: "mediaflow.spotlight.localGrants")
        let library = SpotlightLibrary(defaults: defaults, index: FakeIndex())
        library.enableByDefault(profile, user: try user())
        #expect(library.grants.isEmpty)
        library.enable(profile, user: try user())
        #expect(library.grants[profile.id] != nil)
    }

    @Test func heavyWorkDefersIndexButNeverDelaysRemoval() async throws {
        try await withLibrary { library, index, _ in
            let input = try source(library, items: [item(movieID, people: [credit])])
            var busy = true
            library.isBusy = { busy }
            let task = library.synchronize([input])
            for _ in 0..<100 where library.status != .waiting { try await Task.sleep(for: .milliseconds(5)) }
            #expect(library.status == .waiting && index.batches.isEmpty)
            busy = false
            await task?.value
            #expect(index.visible.count == 2)
            busy = true
            library.disable(profile)
            await library.synchronize([])?.value
            #expect(index.visible.isEmpty && library.status == .off)
        }
    }

    @Test func concurrentPolicyChecksShareOnlyAnActiveRequest() async throws {
        try await withLibrary { library, _, _ in
            let viewer = try user()
            let grant = try #require(library.grants[profile.id])
            var requests = 0
            let source = SpotlightLibrary.Source(profile: profile, grant: grant, isCurrent: { true }, user: {
                requests += 1
                try await Task.sleep(for: .milliseconds(50))
                return viewer
            }, page: { _ in .init(items: [], total: 0) })
            async let opening = library.validate(source)
            async let syncing = library.validate(source)
            let results = try await [opening, syncing]
            #expect(results == [true, true] && requests == 1)
            _ = try await library.validate(source)
            #expect(requests == 2)
        }
    }

    @Test func throttlingDefersImagesWithoutDroppingTitlesOrLosingProgress() async throws {
        try await withLibrary { library, index, _ in
            let titles = try (1...40).map { try item(String(format: "%032x", $0), provider: String($0)) }
            var input = try source(library, items: titles)
            var calls = 0
            input.poster = { _ in
                calls += 1
                if calls > 1 { throw APIError.httpError(statusCode: 429, data: nil) }
                return Data([1, 2])
            }
            await library.synchronize([input])?.value
            #expect(calls == 2 && index.visible.count == 40)
            #expect(library.statistics?.posters == 1 && library.statistics?.posterBytes == 4)
            input.poster = { _ in calls += 1; return Data([9]) }
            await library.synchronize([input], reason: .scheduled)?.value
            #expect(calls == 41 && library.statistics?.posters == 40)
            #expect(library.statistics?.posterBytes == 82)
        }
    }

    @Test func actorPhotoIsSmallAndRemovedWithLastCredit() async throws {
        let photo = try await testPoster(portrait: true)
        let image = try #require(UIImage(data: photo))
        #expect(image.size == CGSize(width: 96, height: 144) && photo.count <= 4096)
        try await withLibrary { library, index, _ in
            var initial = try source(library, items: [item(movieID, tag: "", people: [credit])])
            initial.poster = { request in
                #expect(request.portrait && request.tag == "photo" && request.itemID == actorID)
                #expect(request.queryItems?.contains(URLQueryItem(name: "maxHeight", value: "144")) == true)
                return photo
            }
            await library.synchronize([initial])?.value
            #expect(index.posters.count == 1 && index.visible.count == 2)
            #expect(library.statistics?.photoBytes == photo.count)
            #expect(library.statistics?.availablePosters == 0)
            let noCredit = try source(library, items: [item(movieID, tag: "")])
            await library.synchronize([noCredit], reason: .scheduled)?.value
            #expect(index.visible.count == 1 && index.posters.isEmpty && index.removed.count == 1)
            #expect(library.statistics?.actors == 0 && library.statistics?.photoBytes == 0)
        }
    }

    @Test func statisticsCountLogicalItemsAndOnlyAcceptedJPEGsAcrossLaunches() async throws {
        try await withLibrary { library, index, defaults in
            let movie = try item(movieID, people: [credit])
            let series = try item(seriesID, type: "Series", people: [credit])
            var input = try source(library, items: [movie, series])
            input.poster = { request in
                #expect(library.loadingArtwork && library.statistics?.posters == 0)
                if request.itemID == self.seriesID { throw APIError.httpError(statusCode: 404, data: nil) }
                return Data(repeating: 1, count: request.portrait ? 43 : 91)
            }
            await library.synchronize([input])?.value
            let a = try #require(library.statistics)
            #expect(a.movies == 1 && a.series == 1 && a.actors == 1 && a.count == 3)
            #expect(a.availablePosters == 2 && a.posters == 1)
            #expect(a.availablePhotos == 1 && a.photos == 1 && !library.loadingArtwork)
            #expect(a.posterBytes == 182 && a.photoBytes == 43 && a.textBytes > 0)
            #expect(a.totalBytes == a.textBytes + 225)
            let next = SpotlightLibrary(defaults: defaults, index: index)
            input.poster = { request in
                #expect(request.itemID == self.seriesID)
                return Data(repeating: 2, count: 77)
            }
            await next.synchronize([input])?.value
            let b = try #require(next.statistics)
            #expect(b.posters == 2 && b.posterBytes == 336 && b.totalBytes == a.totalBytes + 154)
            #expect(b.photoBytes == a.photoBytes && b.photos == 1)
            next.disable(profile)
            #expect(next.statistics == nil && !next.loadingArtwork)
            await next.synchronize([])?.value
        }
    }

    @Test func oldPosterWithoutSizeSurvivesUpgradeUntilItsRenewal() async throws {
        try await withLibrary { library, index, _ in
            var input = try source(library, items: [item(movieID)])
            input.poster = { _ in Data([1]) }
            await library.synchronize([input])?.value
            let id = try #require(index.posters.first)
            let v3 = try #require(index.stored[id]?.version?.split(separator: ":").first)
            index.stored[id] = .init(version: String(v3), expiration: .now.addingTimeInterval(2 * 86400), hasOriginal: true)
            var requests = 0
            input.poster = { _ in requests += 1; return Data([1, 2, 3]) }
            await library.synchronize([input], reason: .scheduled)?.value
            #expect(requests == 0 && library.statistics?.posters == 1 && library.statistics?.unmeasuredPosters == 1)
            index.stored[id] = .init(version: String(v3), expiration: .now.addingTimeInterval(600), hasOriginal: true)
            await library.synchronize([input], reason: .scheduled)?.value
            #expect(requests == 1 && library.statistics?.posters == 1 && library.statistics?.unmeasuredPosters == 0)
            #expect(library.statistics?.posterBytes == 6)
        }
    }

    @Test func returningDuringPhotosRechecksAccessWithoutRepeatingCatalog() async throws {
        try await withLibrary { library, index, _ in
            let viewer = try user()
            let grant = try #require(library.grants[profile.id])
            let titles = try (1...4).map { try item(String(format: "%032x", $0), provider: String($0)) }
            var pages = 0, checks = 0, images = 0
            var initial = SpotlightLibrary.Source(profile: profile, grant: grant, isCurrent: { true }, user: {
                checks += 1
                return viewer
            }, page: { _ in
                pages += 1
                return .init(items: titles, total: titles.count)
            })
            let resumed = initial
            initial.poster = { _ in
                images += 1
                if images == 1 { library.synchronize([resumed], reason: .foreground) }
                return Data([1])
            }
            await library.synchronize([initial])?.value
            #expect(checks == 3 && pages == 1 && images == 4)
            #expect(index.posters.count == 4)
        }
    }

    private func testPoster(portrait: Bool = false) async throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 960), format: format)
        let input = renderer.pngData { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 640, height: 960))
            UIColor.yellow.setFill()
            context.fill(CGRect(x: 50, y: 50, width: 540, height: 400))
        }
        let output = await SpotlightPoster.thumbnail(input, portrait: portrait)
        return try #require(output)
    }

    @Test func postersAreSmallLocalJPEGs() async throws {
        let bytes = try await testPoster()
        let image = try #require(UIImage(data: bytes))
        #expect(image.size == CGSize(width: 128, height: 192))
        #expect(bytes.count <= 8192 && bytes.starts(with: [0xff, 0xd8]))
        let invalid = await SpotlightPoster.thumbnail(Data("Invalid".utf8))
        #expect(invalid == nil)
        let cut = await SpotlightPoster.thumbnail(Data(bytes.dropLast(10)))
        #expect(cut == nil)
        let request = SpotlightPoster(itemID: movieID, tag: "image")
        #expect(request.path == "/Items/\(movieID)/Images/Primary")
        #expect(request.requiresAuth && request.bypassesResponseCache && !request.followsRedirects)
        #expect(Set(request.queryItems?.map(\.name) ?? []) == ["tag", "maxWidth", "maxHeight", "quality", "format"])
        let cache = URLCache(memoryCapacity: 100_000, diskCapacity: 0)
        let url = try #require(URL(string: "https://example.invalid/Items/\(movieID)/Images/Primary?tag=image"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        cache.storeCachedResponse(.init(response: response, data: bytes), for: URLRequest(url: url))
        let cached = await request.cachedThumbnail(for: url, cache: cache)
        let other = await request.cachedThumbnail(for: url.appending(queryItems: [.init(name: "different", value: "1")]), cache: cache)
        #expect(cached != nil && other == nil)
    }

    @Test func coldLaunchReusesPostersAndRepairsOnlyMissingEntries() async throws {
        try await withLibrary { library, index, defaults in
            let movie = try item(movieID)
            let series = try item(seriesID, type: "Series", tag: "")
            let bytes = try await testPoster()
            var requests: [String] = []
            var initial = try source(library, items: [movie, series])
            initial.poster = { request in
                #expect(index.visible.count == 2)
                requests.append(request.tag)
                return bytes
            }
            await library.synchronize([initial])?.value
            #expect(index.batches == [2, 1] && index.posters.count == 1)
            let restored = SpotlightLibrary(defaults: defaults, index: index)
            await restored.synchronize([initial])?.value
            #expect(index.clears == 0 && index.batches == [2, 1])
            let lost = try #require(index.visible.first { $0.hasSuffix(seriesID) })
            try await index.remove([lost])
            await restored.synchronize([initial], reason: .scheduled)?.value
            #expect(index.batches == [2, 1, 1] && index.visible.count == 2)
            await restored.synchronize([initial], reason: .manual)?.value
            #expect(requests == ["image"] && index.posters.count == 1)
            var updated = try source(restored, items: [item(movieID, tag: "new"), series])
            updated.poster = initial.poster
            await restored.synchronize([updated], reason: .scheduled)?.value
            #expect(requests == ["image", "new"] && index.posters.count == 1)
            let noArt = try source(restored, items: [item(movieID, tag: "")])
            await restored.synchronize([noArt], reason: .scheduled)?.value
            #expect(index.clears == 0 && index.visible.count == 1 && index.posters.isEmpty)
        }
    }

    @Test func renewsExpiringRecordWithoutClearingItsPosterFirst() async throws {
        try await withLibrary { library, index, _ in
            var initial = try source(library, items: [item(movieID)])
            initial.poster = { _ in Data([1]) }
            await library.synchronize([initial])?.value
            let id = try #require(index.posters.first)
            index.stored[id] = .init(version: index.stored[id]?.version, expiration: Date().addingTimeInterval(600),
                                     hasOriginal: true)
            initial.poster = { _ in
                #expect(index.posters.contains(id))
                return Data([2])
            }
            await library.synchronize([initial], reason: .scheduled)?.value
            let renewed = try #require(index.stored[id])
            #expect(renewed.expiration.timeIntervalSinceNow > 2 * 86400)
            #expect(index.posters.contains(id) && index.batches == [1, 1, 1])
        }
    }

    @Test func failedPosterPreservesTextAndSignOutCancelsPendingArtwork() async throws {
        try await withLibrary { library, index, _ in
            var initial = try source(library, items: [item(movieID)])
            initial.poster = { _ in throw APIError.timeout }
            await library.synchronize([initial])?.value
            #expect(library.status == .ready(1) && index.visible.count == 1 && index.posters.isEmpty)
            initial.poster = { _ in
                library.forgetAll()
                return Data([0])
            }
            await library.synchronize([initial], reason: .manual)?.value
            await library.synchronize([])?.value
            #expect(library.grants.isEmpty && index.visible.isEmpty && index.posters.isEmpty)
            #expect(index.batches == [1, 1])
        }
    }

    @Test func revokedAccessDropsConsentAndRejectsAnOldResultAfterReenable() async throws {
        try await withLibrary { library, index, _ in
            let initial = try source(library, items: [item(movieID)])
            await library.synchronize([initial])?.value
            let child = try user(policy: ["EnableAllFolders": true, "MaxParentalRating": 0])
            let restricted = try source(library, items: [], viewer: child)
            await library.synchronize([restricted], reason: .foreground)?.value
            await library.synchronize([])?.value
            #expect(library.grants.isEmpty && index.visible.isEmpty)
            library.enable(profile, user: try user())
            #expect(!library.isCurrent(initial))
            #expect(library.grants[profile.id]?.id != initial.grant.id)
        }
    }

    @Test func signOutRacingAnAcceptedWriteCleansUpAfterItFinishes() async throws {
        try await withLibrary { library, index, _ in
            let initial = try source(library, items: [item(movieID)])
            index.onWrite = { [weak library] in library?.forgetAll() }
            await library.synchronize([initial])?.value
            await library.synchronize([])?.value
            #expect(index.batches == [1])
            #expect(index.visible.isEmpty && library.grants.isEmpty)
            #expect(library.status == .off)
        }
    }

    @Test func failedRemovalRetriesOnNextLaunch() async throws {
        try await withLibrary { library, index, defaults in
            let initial = try source(library, items: [item(movieID)])
            await library.synchronize([initial])?.value
            index.failsCleanup = true
            library.forget(serverID: profile.serverID)
            await library.synchronize([])?.value
            #expect(library.status == .cleanupFailed)
            let restored = SpotlightLibrary(defaults: defaults, index: index)
            index.failsCleanup = false
            await restored.synchronize([])?.value
            #expect(index.visible.isEmpty && restored.grants.isEmpty)
        }
    }

    @Test func offlineValidationNeverOpensACachedTitle() async throws {
        try await withLibrary { library, index, _ in
            let initial = try source(library, items: [item(movieID)])
            await library.synchronize([initial])?.value
            let offline = SpotlightLibrary.Source(profile: profile, grant: initial.grant, isCurrent: { true },
                                                   user: { throw APIError.timeout }, page: initial.page)
            await library.synchronize([offline], reason: .manual)?.value
            #expect(index.visible.isEmpty)
            #expect(library.status == .failed)
            #expect(library.isCurrent(initial))
        }
    }

    #if targetEnvironment(simulator)
    /// Keep the JPEG, simulated round trip and number of records fixed. Measure
    /// through the real Spotlight write and on-disk cache, without a speed gate.
    @Test(.enabled(if: CSSearchableIndex.isIndexingAvailable()
                   && ProcessInfo.processInfo.environment["MEDIAFLOW_SPOTLIGHT_BENCHMARK"] == "1"))
    func systemIndexAcceptsNegotiatedArtworkBatches() async throws {
        let jpeg = try await testPoster()
        let titles = try (1...96).map {
            try item(String(format: "%032x", $0), provider: String($0), name: "Fixture \($0)")
        }
        let clock = ContinuousClock()
        let processing = await clock.measure {
            for _ in titles { _ = await SpotlightPoster.thumbnail(jpeg) }
        }
        print("[SpotlightBatchTest] JPEG x96 \(processing)")
        for limit in [24, 48, 96, 96, 48, 24] {
            try await withLibrary { _, _, defaults in
                let index = SpotlightIndex(domain: "mediaflow.tests.\(UUID().uuidString)")
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: folder) }
                let library = SpotlightLibrary(defaults: defaults, index: index, snapshots: .init(directory: folder))
                var input = try source(library, items: [])
                var start: ContinuousClock.Instant?
                var calls = 0
                input.plugin = SpotlightServer(supported: { true }, page: { _ in
                    var page = delta(titles, revision: String(repeating: "f", count: 64), total: 96, changes: 96)
                    page.imageBatchLimit = limit
                    return page
                }, pictures: { request in
                    if start == nil { start = clock.now }
                    calls += 1
                    try await Task.sleep(for: .milliseconds(20))
                    return batch(request.ids, jpeg: jpeg)
                })
                await library.synchronize([input])?.value
                let end = clock.now
                try await index.clear()
                let elapsed = try #require(start).duration(to: end)
                print("[SpotlightBatchTest] limit=\(limit) calls=\(calls) elapsed=\(elapsed)")
                #expect(calls == 96 / limit && library.statistics?.posters == 96)
            }
        }
    }
    #endif

    /// Exercise the OS index with synthetic data only. Keep the fixture out of the app's domain.
    @Test(.enabled(if: CSSearchableIndex.isIndexingAvailable()))
    func systemIndexMatchesBothNamesAndClears() async throws {
        let domain = "mediaflow.tests.\(UUID().uuidString)"
        let index = SpotlightIndex(domain: domain)
        let grant = UUID()
        let count = 1379
        let examples = [
            1: ("Интерстеллар", "Interstellar"),
            690: ("Очень странные дела", "Stranger Things"),
            1378: ("Дюнкерк", "Dunkirk"),
            1379: ("Дюна", "Dune")
        ]
        let items = try (1...count).map { n in
            let names = examples[n] ?? ("Пример \(n)", "Example \(n)")
            return try item(String(format: "%032x", n), type: n == 690 ? "Series" : "Movie",
                            provider: String(n), name: names.0, original: names.1)
        }
        var catalog = SpotlightCatalog()
        try await catalog.collect(owner: grant, source: grant) { query in
            let page = items.dropFirst(query.startIndex ?? 0).prefix(query.limit ?? count)
            return .init(items: Array(page), total: count)
        }
        func matches(_ term: String, natural: Bool = false) async throws -> Set<Int> {
            let filter = "domainIdentifier == '\(domain)'"
            let query: CSSearchQuery
            if natural {
                let context = CSUserQueryContext()
                context.filterQueries = [filter]
                query = CSUserQuery(userQueryString: term, userQueryContext: context)
            } else {
                query = CSSearchQuery(queryString: "\(filter) && keywords == '\(term)'cd", queryContext: nil)
            }
            query.protectionClasses = [.complete]
            var found = Set<Int>()
            for try await match in query.results {
                let route = try #require(SpotlightRoute(identifier: match.item.uniqueIdentifier))
                if route.owner == grant, let n = Int(route.itemID, radix: 16) { found.insert(n) }
            }
            return found
        }
        func waitForIndex(_ expected: Int, id: String? = nil, version: String? = nil) async throws -> Bool {
            for _ in 0..<50 {
                let records = try await index.records()
                if records.count == expected, id.flatMap({ records[$0]?.version }) == version,
                   records.allSatisfy({ $0.value.hasOriginal || SpotlightRoute(identifier: $0.key)?.kind == .person }) {
                    return true
                }
                try await Task.sleep(for: .milliseconds(300))
            }
            return false
        }
        do {
            let entries = Array(catalog.entries.values)
            for start in stride(from: 0, to: entries.count, by: 150) {
                try await index.write(Array(entries.dropFirst(start).prefix(150)))
            }
            var dune = try #require(entries.first { $0.names.first == "Дюна" })
            let id = dune.route.identifier
            let complete = try await waitForIndex(count, id: id, version: dune.version)
            try #require(complete)
            for (term, expected) in [("Интерстеллар", [1]), ("Interstellar", [1]),
                                     ("стран", [690]), ("thin", [690]), ("Дюна", [1379]),
                                     ("дюн", [1378, 1379]), ("dun", [1378, 1379])] {
                let actual = try await matches(term)
                #expect(actual == Set(expected), "Поиск \(term)")
                let natural = try await matches(term, natural: true)
                #expect(natural.isSuperset(of: expected), "Обычный запрос \(term)")
            }
            dune.isUpdate = true
            dune.thumbnail = try await testPoster()
            let attributes = dune.searchableItem(domain: domain).attributeSet
            #expect(attributes.thumbnailData == dune.thumbnail && attributes.thumbnailURL == nil)
            try await index.write([dune])
            let updated = try await waitForIndex(count, id: id, version: dune.version)
            #expect(updated)
            let saved = try await index.records()
            #expect(saved[id]?.imageBytes == dune.thumbnail?.count)
            let fingerprint = try #require(dune.posterVersion)
            #expect(saved[id]?.containsPoster(fingerprint) == true)
            let afterUpdate = try await matches("дюн")
            #expect(afterUpdate == [1378, 1379])
            let person = SpotlightRoute(owner: grant, source: grant, kind: .person, itemID: String(format: "%032x", count + 1))
            let actor = SpotlightCatalog.Entry(route: person, names: ["Мэтт Деймон", "Matt Damon"],
                                               year: nil, rating: nil, posterTag: "test", thumbnail: try await testPoster(portrait: true))
            try await index.write([actor])
            let added = try await waitForIndex(count + 1, id: person.identifier, version: actor.version)
            try #require(added)
            for term in ["дейм", "damo"] {
                let partial = try await matches(term, natural: true)
                #expect(partial.contains(count + 1))
            }
            try await index.remove([id])
            let removed = try await waitForIndex(count)
            #expect(removed)
            for term in ["дюн", "dun"] {
                let remaining = try await matches(term)
                #expect(remaining == [1378])
            }
            try await index.clear()
            let deleted = try await waitForIndex(0)
            #expect(deleted)
        } catch {
            try? await index.clear()
            throw error
        }
    }
}
