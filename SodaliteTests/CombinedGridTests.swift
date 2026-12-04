import Foundation
import Testing
@testable import Mediaflow

@MainActor
struct CombinedGridTests {
    final class GridLibrary: JellyfinLibraryServiceProtocol, @unchecked Sendable {
        var all: [JellyfinItem] = []
        var queries: [ItemQuery] = []
        var pageLimit: Int?
        func getItems(userID: String, query: ItemQuery) async throws -> JellyfinItemsResponse {
            queries.append(query)
            let start = query.startIndex ?? 0
            let limit = min(query.limit ?? all.count, pageLimit ?? all.count)
            let items = Array(all.dropFirst(start).prefix(limit))
            return JellyfinItemsResponse(items: items, totalRecordCount: query.enableTotalRecordCount == false ? 0 : all.count)
        }
        func getLibraries(userID: String) async throws -> [JellyfinLibrary] { [] }
        func getResumeItems(userID: String, mediaType: String, limit: Int) async throws -> JellyfinItemsResponse { .init(items: [], totalRecordCount: 0) }
        func getNextUp(userID: String, seriesID: String?, limit: Int, rewatching: Bool) async throws -> JellyfinItemsResponse { .init(items: [], totalRecordCount: 0) }
        func getLatestMedia(userID: String, parentID: String?, includeItemTypes: [ItemType]?, limit: Int) async throws -> [JellyfinItem] { [] }
        func getGenres(userID: String) async throws -> [NamedItem] { [] }
    }

    @Test func pagerSourcesCarryTheGridQueryToEachServerWithItsUser() async throws {
        let a = GridLibrary(); let b = GridLibrary()
        b.all = [try JSONDecoder().decode(JellyfinItem.self, from: Data(#"{"Id":"b1","Name":"x","Type":"Movie"}"#.utf8))]
        let sources = [HomeSource(serverID: "a", serverName: "A", userID: "u-a", libraryService: a, isActive: true),
                       HomeSource(serverID: "b", serverName: "B", userID: "u-b", libraryService: b, isActive: false)]
        let query = ItemQuery(includeItemTypes: [.movie], sortBy: "SortName", sortOrder: "Ascending", limit: 50,
                              genres: ["Drama"], fields: JellyfinEndpoint.homeRowFields)
        let pagerSources = MergedPager.sources(from: sources, query: query)
        let page = await MergedPager(sources: pagerSources, sort: .default, pageSize: 50).nextPage()
        #expect(page.map(\.serverID) == ["b"])
        #expect(b.queries.first?.genres == ["Drama"])
        #expect(b.queries.first?.startIndex == 0)
        #expect(b.queries.first?.toQueryItems().contains { $0.name == "EnableTotalRecordCount" } == false)
    }

    @Test func titleScanSkipsCountingAndReadsShortPagesUntilEmpty() async throws {
        let library = GridLibrary()
        library.pageLimit = 2
        library.all = try (0..<5).map { index in
            let data = Data(#"{"Id":"\#(index)","Name":"Title \#(index)","Type":"Movie"}"#.utf8)
            return try JSONDecoder().decode(JellyfinItem.self, from: data)
        }
        let source = HomeSource(serverID: "a", serverName: "A", userID: "u-a", libraryService: library, isActive: true)
        let query = ItemQuery(sortBy: "SortName", filters: ["IsUnplayed"], fields: JellyfinEndpoint.homeRowFields)

        let items = try await FilteredGridView.loadTitlePages(source: source, query: query)

        #expect(items.map(\.id) == library.all.map(\.id))
        #expect(items.allSatisfy { $0.serverID == source.serverID })
        #expect(library.queries.compactMap(\.startIndex) == [0, 2, 4, 5])
        let noCount = URLQueryItem(name: "EnableTotalRecordCount", value: "false")
        #expect(library.queries.allSatisfy { $0.filters == ["IsUnplayed"] && $0.toQueryItems().contains(noCount) })
    }
}
