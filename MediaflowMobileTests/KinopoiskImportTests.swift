import Foundation
import Testing
import WebKit
@testable import Mediaflow

@MainActor
struct KinopoiskImportTests {
    private let id = "990000000000001"
    private let csv = Data("title_ru,title_orig,year,rating,date,film_url,film_id\r\n,,,10,,https://www.kinopoisk.ru/series/9900001/,9900001\r\n".utf8)

    @Test(arguments: [KinopoiskImportRequest.Mode.watched, .watchedAndRatings])
    func oneCompleteExportReachesOnlyTheCurrentPlugin(mode: KinopoiskImportRequest.Mode) async throws {
        let wire = ImportTransport()
        let client = client(using: wire)
        var pages: [KinopoiskReadingProgress?] = []
        let result = try await client.importKinopoisk(.init(mode: mode, profileId: id, csv: nil),
            viewerID: "viewer", token: "fixture", isCurrent: { true }, readRatings: { source, current, page in
                #expect(source == id && current())
                page(.init(page: 1, totalPages: nil))
                page(.init(page: 1, totalPages: 2))
                page(.init(page: 2, totalPages: 2))
                #expect(wire.imports.isEmpty)
                return csv
            }, readingPage: { pages.append($0) })
        #expect(pages == [.init(page: 1, totalPages: nil), .init(page: 1, totalPages: 2), .init(page: 2, totalPages: 2), nil])
        #expect(result.rows == 1 && wire.imports.count == 1)
        #expect(result.appliedItemIds == nil) // Older plugins still provide the counters.
        let request = try #require(wire.imports.first)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization")?.contains("fixture") == true)
        let body = try #require(request.httpBody)
        let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
        #expect(payload == ["csv": csv.base64EncodedString(), "mode": mode.rawValue])
    }

    @Test(arguments: ["viewer", "token", "server", "source", "plugin"])
    func failureBeforeSubmissionIssuesNoImport(reason: String) async throws {
        let wire = ImportTransport()
        let client = client(using: wire)
        wire.supported = reason != "plugin"
        var current = true
        var attemptedRead = false
        do {
            _ = try await client.importKinopoisk(.init(mode: .watched, profileId: id, csv: nil),
                viewerID: "viewer", token: "fixture", isCurrent: { current }, readRatings: { _, _, progress in
                    attemptedRead = true
                    progress(.init(page: 1, totalPages: nil))
                    switch reason {
                    case "viewer": current = false
                    case "token": client.accessToken = "other-fixture"
                    case "server": client.baseURL = URL(string: "https://other.invalid")
                    default: throw KinopoiskImportError.unavailable
                    }
                    return csv
                }, readingPage: { _ in })
            Issue.record("An incomplete or stale import succeeded")
        } catch {
            if reason == "source" || reason == "plugin" {
                #expect(error as? KinopoiskImportError == (reason == "source" ? .unavailable : .plugin))
            } else {
                #expect(error is CancellationError)
            }
        }
        #expect(attemptedRead == (reason != "plugin"))
        #expect(wire.imports.isEmpty)
    }

    @Test func fileSkipsBrowserAndServerReaderReceivesOnlyID() async throws {
        let wire = ImportTransport()
        let client = client(using: wire)
        _ = try await client.importKinopoisk(.init(mode: .watched, profileId: nil, csv: csv),
            viewerID: "viewer", token: "fixture", isCurrent: { true }, readRatings: { _, _, _ in
                Issue.record("File import started a browser")
                throw KinopoiskImportError.unavailable
            }, readingPage: { _ in })
        _ = try await client.importKinopoisk(.init(mode: .watched, profileId: id, csv: nil),
            viewerID: "viewer", token: "fixture", isCurrent: { true }, readRatings: nil, readingPage: { _ in })
        #expect(wire.imports.count == 2)
        let second = try #require(wire.imports.last?.httpBody)
        #expect(try JSONSerialization.jsonObject(with: second) as? [String: String] == ["profileId": id, "mode": "watched"])
    }

    @Test func phoneHandoffBindsServerAndViewerWithoutIncludingCredentials() throws {
        let profile = ProfileKey(serverID: "1111-ABCD", userID: "2222-EF01")
        let handoff = try #require(KinopoiskHandoff(sourceID: id, mode: .watchedAndRatings, profile: profile))
        let incoming = try #require(KinopoiskHandoff(url: handoff.url))
        #expect(incoming == handoff)
        #expect(incoming.matches(ProfileKey(serverID: "1111abcd", userID: "2222ef01")))
        #expect(!incoming.matches(ProfileKey(serverID: "1111abcd", userID: "3333ef01")))
        #expect(!incoming.matches(ProfileKey(serverID: "2222abcd", userID: "2222ef01")))
        #expect(!incoming.matches(nil))
        for suffix in ["?target=other", "#token", "/extra"] {
            #expect(KinopoiskHandoff(url: try #require(URL(string: handoff.url.absoluteString + suffix))) == nil)
        }
    }

    @Test func acceptsAnIDOrAProfileLinkFromKinopoiskOnly() {
        for source in [id, "  \(id)\n", "kinopoisk.ru/user/\(id)/", "https://www.kinopoisk.ru/user/\(id)/votes/list/?page=2#list"] {
            #expect(KinopoiskImportRequest.sourceID(from: source) == id)
        }
        for source in ["https://kinopoisk.ru.evil.invalid/user/\(id)/", "https://kinopoisk.ru@other.invalid/user/\(id)/",
                       "https://www.kinopoisk.ru:123/user/\(id)/", "https://www.kinopoisk.ru/user/nickname/", "user/\(id)",
                       "https://kinopoisk.ru/user/%39\(id.dropFirst())/", "0\(id)"] {
            #expect(KinopoiskImportRequest.sourceID(from: source) == nil)
        }
    }

    @Test func sourcePosterUsesOnlyAValidatedPublicTitleID() {
        func posterURL(_ key: String) -> String? {
            let title = KinopoiskPreview.Title(key: key, title: nil, originalTitle: nil, year: nil, rating: 7,
                                               matchNote: .unmatched, candidates: [])
            return title.sourcePosterURL?.absoluteString
        }
        let host = "https://st.kp.yandex.net/images/film_iphone"
        #expect(posterURL("film/9900001") == "\(host)/iphone360_9900001.jpg")
        #expect(posterURL("series/9900002") == "\(host)/iphone360_9900002.jpg")
        for key in ["user/9900001", "film/00001", "film/9900001/", "film/extra/9900001", "film/12?name=x"] {
            #expect(posterURL(key) == nil)
        }
    }

    @Test func previewApplyAndUndoUseDistinctRequestsForTheCurrentViewer() async throws {
        let wire = ImportTransport()
        let client = client(using: wire)
        var current = true
        let preview = try await client.previewKinopoisk(.init(mode: .ratings, profileId: id, csv: nil),
            viewerID: "viewer", token: "fixture", isCurrent: { current }, readRatings: { value, live, _ in
                #expect(value == id && live())
                return csv
            }, readingPage: { _ in })
        #expect(preview.id == wire.previewID && wire.imports.isEmpty)
        #expect(wire.workflow.map { $0.url?.lastPathComponent } == ["preview"])
        let previewRequest = try #require(wire.workflow.first?.httpBody)
        #expect(try JSONSerialization.jsonObject(with: previewRequest) as? [String: String] == ["mode": "ratings", "csv": csv.base64EncodedString()])
        let selected = KinopoiskSelection(previewId: preview.id, excluded: ["film/9900002"], choices: ["series/9900001": wire.previewID])
        current = false
        await #expect(throws: CancellationError.self) { try await client.applyKinopoisk(selected, isCurrent: { current }) }
        #expect(wire.workflow.count == 1)
        current = true
        let result = try await client.applyKinopoisk(selected, isCurrent: { current })
        #expect(result.ratingsAdded == 1 && result.undo?.id == wire.previewID)
        let undone = try await client.undoKinopoisk(wire.previewID, isCurrent: { current })
        #expect(undone.ratingsRemoved == 1 && undone.unmarked == 0)
        await client.discardKinopoiskPreview(preview.id, isCurrent: { current })
        #expect(wire.workflow.map { $0.url?.lastPathComponent } == ["preview", "apply", "undo", preview.id.uuidString])
        #expect(wire.workflow.last?.httpMethod == "DELETE")
    }

    @Test func catalogOnlyAutoMatchesTheSameTitleYearAndType() {
        let entry = KinopoiskPreview.Title(key: "film/9900001", title: "Северный ветер", originalTitle: "North Wind",
                                            year: 2022, rating: 7, matchNote: .unmatched, candidates: [])
        func media(_ id: Int, _ title: String, _ year: Int, _ type: SeerrMediaType = .movie) -> SeerrMedia {
            SeerrMedia(id: id, mediaType: type, title: title, name: nil, originalTitle: nil, originalName: nil, overview: nil,
                        posterPath: nil, backdropPath: nil, releaseDate: "\(year)-01-01", firstAirDate: nil, voteAverage: nil, mediaInfo: nil)
        }
        let film = media(70, "North Wind", 2022)
        let laterFilm = media(71, "North Wind", 2023)
        let series = media(72, "North Wind", 2022, .tv)
        let similar = media(73, "North Wind Returns", 2022)
        let otherExact = media(74, "СЕВЕРНЫЙ ВЕТЕР", 2022)
        #expect(KinopoiskCatalogMatching.matches(entry, among: [film, laterFilm, series, similar]) == [film])
        #expect(KinopoiskCatalogMatching.matches(entry, among: [film, otherExact, laterFilm]) == [film, otherExact])
    }

    @Test func catalogLookupUsesAReadOnlyPreviewChoiceForTheCurrentViewer() async throws {
        let wire = ImportTransport()
        let client = client(using: wire)
        let reference = KinopoiskCatalogReference(tmdbId: 701, series: true, tvdbId: 702, imdbId: "tt9900701")
        let key = "series/9900001"
        await #expect(throws: CancellationError.self) {
            try await client.kinopoiskCatalogMatches(previewID: wire.previewID, key: key, reference: reference, isCurrent: { false })
        }
        #expect(wire.workflow.isEmpty)
        let matches = try await client.kinopoiskCatalogMatches(previewID: wire.previewID, key: key, reference: reference, isCurrent: { true })
        #expect(matches.count == 1 && matches.first?.id == wire.previewID && matches.first?.rate == true)
        #expect(wire.imports.isEmpty && wire.workflow.count == 1)
        let request = try #require(wire.workflow.first)
        #expect(request.url?.path == "/jellyfin/Mediaflow/v1/imports/kinopoisk/preview/\(wire.previewID.uuidString)/catalog")
        #expect(request.httpMethod == "POST")
        let body = try #require(request.httpBody)
        let sent = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(Set(sent.keys) == ["key", "series", "tmdbId", "tvdbId", "imdbId"])
        #expect(sent["key"] as? String == key && sent["series"] as? Bool == true)
        #expect(sent["tmdbId"] as? Int == 701 && sent["tvdbId"] as? Int == 702 && sent["imdbId"] as? String == "tt9900701")
    }

    @Test func importHistoryPersistsPerProfileAndMergesOnlyConfirmedItems() throws {
        let suite = "KinopoiskHistoryTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = ProfileKey(serverID: "test-server", userID: "test-viewer")
        let key = KinopoiskImportHistory.key(for: profile)
        let first = UUID()
        let second = UUID()
        let initial = KinopoiskImportHistory.merging([first], into: Data())
        defaults.set(initial, forKey: key)
        let reopened = try #require(UserDefaults(suiteName: suite))
        let firstImport = try #require(reopened.data(forKey: key))
        #expect(KinopoiskImportHistory.itemIDs(in: firstImport) == [first])
        let updated = KinopoiskImportHistory.merging([second, first, second], into: firstImport)
        #expect(KinopoiskImportHistory.itemIDs(in: updated) == [second, first])
        #expect(KinopoiskImportHistory.merging([], into: updated) == updated)
        #expect(KinopoiskImportHistory.itemIDs(in: Data([9])).isEmpty)
        for other in [ProfileKey(serverID: "test-server", userID: "other-viewer"),
                      ProfileKey(serverID: "other-server", userID: "test-viewer")] {
            #expect(reopened.data(forKey: KinopoiskImportHistory.key(for: other)) == nil)
        }
    }

    @Test func opensOnlyReturnedCardsInHistoryOrderAtTheCurrentServer() async throws {
        let film = UUID()
        let series = UUID()
        let missing = UUID()
        let wire = ImportTransport()
        wire.appliedItemIDs = [film, series]
        wire.cards = [
            ["Id": series.uuidString.lowercased().replacingOccurrences(of: "-", with: ""), "Name": "Fixture Series", "Type": "Series"],
            ["Id": film.uuidString, "Name": "Fixture Film", "Type": "Movie"]
        ]
        let client = client(using: wire)
        let imported = try await client.importKinopoisk(.init(mode: .watchedAndRatings, profileId: nil, csv: csv),
            viewerID: "viewer", token: "fixture", isCurrent: { true }, readingPage: { _ in })
        #expect(imported.appliedItemIds == [film, series])
        let profile = ProfileKey(serverID: "test-server", userID: "viewer")
        let titles = try await client.kinopoiskImportedItems([film, missing, series], profile: profile, isCurrent: { true })
        #expect(titles.map(\.type) == [.movie, .series])
        #expect(titles.allSatisfy { $0.serverID == profile.serverID })
        let body = try #require(wire.historyRequests.first?.httpBody)
        let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: [String]])
        #expect(payload == ["itemIds": [film.uuidString, missing.uuidString, series.uuidString]])
    }

    @Test func onlyGuestNavigationAndSameProfilePaginationAreAllowed() throws {
        let first = try #require(URL(string: "https://www.kinopoisk.ru/user/\(id)/votes/list/"))
        #expect(try KinopoiskRatingsReader.nextPage("?page=2#list", relativeTo: first, first: first).absoluteString == first.absoluteString + "?page=2")
        for link in ["https://other.invalid/?page=2", "/user/9700001/votes/list/?page=2", "?bad=2", "#other"] {
            #expect(throws: KinopoiskImportError.self) { try KinopoiskRatingsReader.nextPage(link, relativeTo: first, first: first) }
        }
        for (address, method, allowed) in [
            ("https://sso.passport.yandex.ru/push", "GET", true),
            ("https://sso.kinopoisk.ru/install", "POST", true),
            ("https://sso.kinopoisk.ru/authorize", "POST", false),
            ("https://passport.yandex.ru/auth", "GET", false),
            ("https://foreign.invalid/install", "POST", false),
            ("http://sso.kinopoisk.ru/install", "POST", false)
        ] {
            #expect(KinopoiskRatingsReader.allowsNavigation(try #require(URL(string: address)), method: method, isRatingsPage: false) == allowed)
        }
        #expect(!KinopoiskRatingsReader.allowsNavigation(first, method: "POST", isRatingsPage: true))
    }

    @Test func bothPublicLayoutsYieldTypedIDsScoresAndPublicTitleMetadata() async throws {
        let table = """
        <table class="ratings"><tr class="js-rating-item"><td><a class="js-tooltip" href="/film/9900002/">Северный, ветер</a><span class="gray">North Wind, 2022</span></td><td class="rating">9</td></tr>
        <tr class="js-rating-item"><td><a class="js-tooltip" href="https://other.invalid/film/9900003/"></a></td><td class="rating">8</td></tr></table>
        <div class="paginator"><a rel="next" href="?page=2#list">»</a><span class="pagesFromTo">1–2 из 3</span></div>
        """
        let first = try await inspect(table)
        #expect(first["state"] as? String == "ready" && first["total"] as? Int == 3)
        #expect(first["rows"] as? Int == 2 && first["next"] as? String == "?page=2#list")
        #expect(first["csv"] as? String == "\"Северный, ветер\",North Wind,2022,9,,https://www.kinopoisk.ru/film/9900002/,9900002\r\n,,,,,,\r\n")
        let list = """
        <div class="profileFilmsList"><div class="item"><div class="nameRus"><a href="/series/9900001/">Северный ветер</a></div><div class="nameEng">North Wind</div>
        <script type="text/plain">ur_data.push({rating: '10'})</script></div></div>
        """
        let last = try await inspect(list)
        #expect(last["state"] as? String == "ready" && last["next"] as? String == "")
        #expect(last["csv"] as? String == "Северный ветер,North Wind,,10,,https://www.kinopoisk.ru/series/9900001/,9900001\r\n")
    }

    @Test func privateChangedAndIncompletePagesDoNotBecomeEmptyExports() async throws {
        for (html, state) in [
            ("<input type=password>", "unavailable"),
            ("<title>Captcha</title><div class='profileFilmsList'></div>", "unavailable"),
            ("<article>Профиль закрыт</article>", "pending"),
            ("<div class='profileFilmsList'><a href='/film/99/'>new layout</a></div>", "unavailable"),
            ("<table class='ratings'></table><div class='paginator'><a>2</a></div>", "unavailable"),
            ("<table class='ratings'></table><div class='paginator'><b class='current'>1</b><a>3</a></div>", "unavailable"),
            ("<table class='ratings'></table>", "ready")
        ] {
            let result = try await inspect(html)
            #expect(result["state"] as? String == state)
        }
    }

    @Test func pageCountUsesThePaginatorOrWaitsUntilTheLastPage() async throws {
        let pager = "<table class='ratings'></table><div class='paginator'><a rel='next' href='?page=2#list'>»</a>"
        let explicit = try await inspect(pager + "<a rel='last' href='?page=14#list'>В конец</a></div>")
        let unrelated = try await inspect(pager + "<a rel='last' href='/user/9700001/votes/list/?page=99'>В конец</a></div>")
        #expect(explicit["lastPage"] as? Int == 14)
        #expect(unrelated["lastPage"] as? Int == nil)
        #expect(KinopoiskRatingsReader.pageTotal(current: 1, hasNext: true, lastPage: explicit["lastPage"] as? Int,
                                                ratingCount: nil, firstPageRows: 50) == 14)
        #expect(KinopoiskRatingsReader.pageTotal(current: 1, hasNext: true, lastPage: nil, ratingCount: 675, firstPageRows: 50) == 14)
        #expect(KinopoiskRatingsReader.pageTotal(current: 13, hasNext: true, lastPage: nil, ratingCount: nil, firstPageRows: 50) == nil)
        #expect(KinopoiskRatingsReader.pageTotal(current: 14, hasNext: false, lastPage: nil, ratingCount: nil, firstPageRows: 50) == 14)
        #expect(KinopoiskRatingsReader.pageTotal(current: 1, hasNext: false, lastPage: nil, ratingCount: 1, firstPageRows: 1) == 1)
    }

    @Test func guestBrowserFinishesDelayedPageScriptsWithoutCookiesOrAWindow() async throws {
        let web = try await KinopoiskRatingsReader.makeGuestWebView()
        defer { web.stopLoading() }
        let config = web.configuration
        #expect(!config.websiteDataStore.isPersistent)
        #expect(await config.websiteDataStore.httpCookieStore.cookiePolicy == .disallow)
        #expect(config.defaultWebpagePreferences.preferredContentMode == .desktop)
        try #require(config.preferences.inactiveSchedulingPolicy == .none)
        let url = try #require(URL(string: "https://www.kinopoisk.ru/user/\(id)/votes/list/"))
        web.loadHTMLString("""
            <script>window.addEventListener('load', () => setTimeout(() => {document.title = 'finished'}, 200));</script>
            """, baseURL: url)
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while web.title != "finished" {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func inspect(_ html: String) async throws -> [String: Any] {
        let url = try #require(URL(string: "https://www.kinopoisk.ru/user/\(id)/votes/list/"))
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        defer { web.stopLoading() }
        web.loadHTMLString(html, baseURL: url)
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while web.isLoading || web.url == nil {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(50))
        }
        let path = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath)
        let value = try await web.callAsyncJavaScript(KinopoiskRatingsReader.inspectPage,
            arguments: ["path": path, "pageNumber": ""],
            in: nil, contentWorld: .defaultClient)
        return try #require(value as? [String: Any])
    }

    private func client(using transport: ImportTransport) -> JellyfinClient {
        let client = JellyfinClient(httpClient: transport)
        client.baseURL = URL(string: "https://fixture.invalid/jellyfin")
        client.accessToken = "fixture"
        return client
    }

    private final class ImportTransport: HTTPClientProtocol, @unchecked Sendable {
        var imports: [URLRequest] = []
        var historyRequests: [URLRequest] = []
        var cards: [[String: String]] = []
        var appliedItemIDs: [UUID]?
        var workflow: [URLRequest] = []
        let previewID = UUID()
        var supported = true

        func request<T: Decodable>(baseURL: URL, endpoint: APIEndpoint, headers: [String: String], responseType: T.Type) async throws -> T {
            if endpoint.path == "/Mediaflow/v1/capabilities" {
                let capabilities = #"{"apiVersion":1,"features":["kinopoiskImport","kinopoiskPreview"]}"#
                return try JSONDecoder().decode(T.self, from: Data((supported ? capabilities : #"{"apiVersion":1,"features":[]}"#).utf8))
            }
            if endpoint.path == "/Mediaflow/v1/imports/kinopoisk/items" {
                #expect(endpoint.method == .post && endpoint.bypassesResponseCache)
                historyRequests.append(try HTTPClient().buildRequest(baseURL: baseURL, endpoint: endpoint, headers: headers))
                return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: cards))
            }
            if endpoint.path.hasPrefix("/Mediaflow/v1/imports/kinopoisk/") {
                workflow.append(try HTTPClient().buildRequest(baseURL: baseURL, endpoint: endpoint, headers: headers))
                let reply: String
                switch endpoint.path.split(separator: "/").last {
                case "preview":
                    reply = #"{"id":"\#(previewID)","rows":1,"invalid":0,"duplicates":0,"titles":[],"catalogMatching":true}"#
                case "catalog":
                    reply = #"[{"itemId":"\#(previewID)","tmdbId":701,"mark":false,"rate":true,"watchNote":"series","name":"Synthetic Series","year":2021,"libraries":["TV"]}]"#
                case "apply":
                    reply = #"{"rows":1,"marked":0,"ratingsAdded":1,"ratingsPreserved":0,"alreadyPlayed":0,"seriesSkipped":0,"progressPreserved":0,"unmatched":0,"ambiguous":0,"invalid":0,"duplicates":0,"errors":0,"interrupted":false,"undo":{"id":"\#(previewID)","previous":"AQ=="}}"#
                case "undo":
                    reply = #"{"unmarked":0,"ratingsRemoved":1,"preserved":0,"errors":0,"restoredItemIds":[]}"#
                default:
                    throw APIError.invalidResponse
                }
                return try JSONDecoder().decode(T.self, from: Data(reply.utf8))
            }
            try #require(endpoint.path == "/Mediaflow/v1/imports/kinopoisk" && endpoint.bypassesResponseCache)
            imports.append(try HTTPClient().buildRequest(baseURL: baseURL, endpoint: endpoint, headers: headers))
            let result = #"{"rows":1,"marked":0,"ratingsAdded":0,"ratingsPreserved":0,"alreadyPlayed":0,"seriesSkipped":0,"progressPreserved":0,"unmatched":1,"ambiguous":0,"invalid":0,"duplicates":0,"errors":0,"interrupted":false}"#
            if let appliedItemIDs {
                let updated = result.dropLast() + ",\"appliedItemIds\":" + String(decoding: try JSONEncoder().encode(appliedItemIDs), as: UTF8.self) + "}"
                return try JSONDecoder().decode(T.self, from: Data(updated.utf8))
            }
            return try JSONDecoder().decode(T.self, from: Data(result.utf8))
        }

        func request(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws {
            try #require(endpoint.method == .delete)
            workflow.append(try HTTPClient().buildRequest(baseURL: baseURL, endpoint: endpoint, headers: headers))
        }

        func requestData(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
            throw APIError.invalidResponse
        }
    }
}
