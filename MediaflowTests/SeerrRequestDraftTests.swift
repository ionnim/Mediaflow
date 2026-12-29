import Testing
import Foundation
@testable import Mediaflow
#if os(iOS)
import SwiftUI
import Synchronization
import UIKit
import XCTest
#endif

/// The request draft is what the request sheet edits and submits, pulled out of CatalogDetailView so
/// the rules (what may be submitted, what goes in the payload, what gets preselected) are checkable
/// without a view (upstream #132).
@MainActor
struct SeerrRequestDraftTests {

    @Test func librarySeasonsKeepLocalFilesAndOfferMissingNumbersOnce() throws {
        let local = try JSONDecoder().decode([JellyfinItem].self, from: Data("""
        [{"Id":"extras","Name":"Specials","Type":"Season","IndexNumber":0},
         {"Id":"s1","Name":"Season 1","Type":"Season","IndexNumber":1,"ChildCount":7},
         {"Id":"s3","Name":"Season 3","Type":"Season","IndexNumber":3},
         {"Id":"s4","Name":"Season 4","Type":"Season","IndexNumber":4,"ChildCount":0},
         {"Id":"s5","Name":"Season 5","Type":"Season","IndexNumber":5,"LocationType":"Virtual"}]
        """.utf8))
        let options = SeriesSeasonChoice.merge(local, catalog: [5, 1, 0, 4, 2, 2].map { season($0) })
        #expect(options.map(\.id) == [.library("extras"), .library("s1"), .catalog(2),
                                     .library("s3"), .catalog(4), .catalog(5)])
        #expect(SeriesSeasonChoice.merge(local, catalog: []).map(\.id) == local.map { .library($0.id) })
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42)
        draft.prepareSeasons(options.compactMap(\.missing), preferredSeason: 4)
        draft.applySeasonReleases([:]) { _ in nil }
        #expect(draft.seasonsPayload == [4])
        draft.updateQueuedSeasons([4])
        #expect(!draft.canSubmit)
    }

    @Test func catalogDetailCannotMixEpisodesAndMoviesWithTheSameNumber() throws {
        let series = SeerrMedia.stub(tmdbID: 42, mediaType: .tv)
        let movie = SeerrMedia.stub(tmdbID: 42, mediaType: .movie)
        let otherSeries = SeerrMedia.stub(tmdbID: 43, mediaType: .tv)
        let old = CatalogDetailPayload.series(try JSONDecoder().decode(SeerrTVDetail.self, from: Data(
            #"{"id":42,"name":"Гарри Поттер","seasons":[{"id":7,"seasonNumber":1,"episodeCount":8}]}"#.utf8
        )))
        let new = CatalogDetailPayload.movie(try JSONDecoder().decode(SeerrMovieDetail.self, from: Data(
            #"{"id":42,"title":"Знакомство с Факерами"}"#.utf8
        )))

        var visible = try old.validated(for: series)
        #expect(visible.series(for: series)?.seasons?.first?.episodeCount == 8)
        #expect(visible.series(for: movie) == nil)
        #expect(visible.series(for: otherSeries) == nil)
        visible = try new.validated(for: movie)
        // Simulate a late completion from the replaced page.
        #expect(throws: APIError.self) { visible = try old.validated(for: movie) }
        #expect(throws: APIError.self) { _ = try old.validated(for: otherSeries) }
        #expect(visible.movie(for: movie)?.title == "Знакомство с Факерами")
        #expect(visible.series(for: series) == nil)
        #expect(visible.movie(for: series) == nil)
    }

    @Test func catalogDetailCancelsLateResponsesAndSeparatesProfiles() async throws {
        let media = SeerrMedia.stub(tmdbID: 12, mediaType: .tv)
        func page(_ item: SeerrMedia, profile: String = "a", server: String = "one", user: Int = 1) -> CatalogDetailIdentity {
            .init(media: item, profile: .init(serverID: "home", userID: profile), server: server, user: user)
        }
        let current = page(media)
        #expect(current == page(.stub(tmdbID: 12, mediaType: .tv, title: "Обновлённое название")))
        #expect(current != page(.stub(tmdbID: 12, mediaType: .movie)))
        #expect(current != page(.stub(tmdbID: 13, mediaType: .tv)))
        #expect(current != page(media, profile: "b"))
        #expect(current != page(media, server: "two"))
        #expect(current != page(media, user: 2))

        let detail = try JSONDecoder().decode(SeerrTVDetail.self, from: Data(#"{"id":12,"name":"Сериал"}"#.utf8))
        let cancelled = Task { @MainActor in
            do {
                _ = try CatalogDetailPayload.series(detail).validated(for: media)
                return false
            } catch { return error is CancellationError }
        }
        // This actor has not yielded to the child yet.
        cancelled.cancel()
        #expect(await cancelled.value)
    }

    // MARK: - Fixtures

    private func season(_ n: Int, episodeCount: Int = 10, airDate: String? = nil) -> SeerrSeason {
        SeerrSeason(
            id: n * 100,
            seasonNumber: n,
            name: "Season \(n)",
            overview: nil,
            episodeCount: episodeCount,
            airDate: airDate,
            posterPath: nil
        )
    }

    private func prepareReleasedSeasons(
        _ numbers: [Int], in draft: SeerrRequestDraft, status: (Int) -> SeerrMediaStatus? = { _ in .available }
    ) {
        draft.prepareSeasons(numbers.map { season($0) }, preferredSeason: nil)
        draft.applySeasonReleases(Dictionary(uniqueKeysWithValues: numbers.map { ($0, .complete) }), status: status)
    }

    private func schedule(_ dates: [String?]) -> SeerrSeasonDetail {
        SeerrSeasonDetail(
            id: 100, seasonNumber: 1, name: nil, overview: nil, airDate: nil,
            episodes: dates.enumerated().map { index, date in
                SeerrEpisode(
                    id: index + 1, episodeNumber: index + 1, seasonNumber: 1, name: nil, overview: nil,
                    stillPath: nil, airDate: date, voteAverage: nil, runtime: nil
                )
            }
        )
    }

    private func details(
        serverID: Int = 3,
        activeProfileID: Int? = 7,
        activeDirectory: String? = "/tv",
        languageProfileID: Int? = 9,
        profileIDs: [Int] = [7, 8],
        rootFolders: [String] = ["/tv", "/tv-4k"],
        tags: [SeerrTag] = [.init(id: 1, label: "kids"), .init(id: 2, label: "german")],
        activeTags: [Int]? = nil
    ) -> SeerrServiceDetails {
        SeerrServiceDetails(
            server: SeerrServiceServer(
                id: serverID,
                name: "Sonarr",
                isDefault: true,
                is4k: false,
                activeProfileId: activeProfileID,
                activeDirectory: activeDirectory,
                activeLanguageProfileId: languageProfileID,
                activeTags: activeTags
            ),
            profiles: profileIDs.map { SeerrQualityProfile(id: $0, name: "P\($0)") },
            rootFolders: rootFolders.enumerated().map { SeerrRootFolder(id: $0.offset, path: $0.element, freeSpace: nil) },
            languageProfiles: nil,
            tags: tags
        )
    }

    private func user(permissions: Int) throws -> SeerrUser {
        try JSONDecoder().decode(SeerrUser.self, from: Data(
            #"{ "id": 17, "username": "viewer", "displayName": "Movie Viewer", "permissions": \#(permissions) }"#.utf8
        ))
    }

    private final class CreateSpy: SeerrRequestServiceProtocol, @unchecked Sendable {
        struct Call {
            let mediaType: SeerrMediaType
            let tmdbID: Int
            let seasons: [Int]?
            let serverID: Int?
            let profileID: Int?
            let rootFolder: String?
            let languageProfileID: Int?
            let tags: [Int]?
        }
        var calls: [Call] = []
        var throwsOnCreate: Error?

        func createRequest(
            mediaType: SeerrMediaType, tmdbID: Int, seasons: [Int]?, serverID: Int?,
            profileID: Int?, rootFolder: String?, languageProfileID: Int?, tags: [Int]?
        ) async throws -> SeerrRequest {
            calls.append(Call(
                mediaType: mediaType, tmdbID: tmdbID, seasons: seasons, serverID: serverID,
                profileID: profileID, rootFolder: rootFolder,
                languageProfileID: languageProfileID, tags: tags
            ))
            if let throwsOnCreate { throw throwsOnCreate }
            let json = #"{"id": 1, "status": 1, "type": "tv"}"#
            return try JSONDecoder().decode(SeerrRequest.self, from: Data(json.utf8))
        }
        func myRequests(userID: Int, take: Int, skip: Int, sort: SeerrRequestSort) async throws -> SeerrRequestsResult { throw Boom() }
        func allRequests(filter: SeerrRequestFilter, take: Int, skip: Int) async throws -> SeerrRequestsResult { throw Boom() }
        func approveRequest(requestID: Int) async throws -> SeerrRequest { throw Boom() }
        func retryRequest(requestID: Int) async throws -> SeerrRequest { throw Boom() }
        func declineRequest(requestID: Int) async throws -> SeerrRequest { throw Boom() }
        func deleteRequest(requestID: Int) async throws { throw Boom() }
        func updateRequest(requestID: Int, body: SeerrRequestUpdateBody) async throws -> SeerrRequest { throw Boom() }
    }

    private final class ConfigSpy: SeerrServiceConfigServiceProtocol, @unchecked Sendable {
        var sonarrDetailsToReturn: SeerrServiceDetails?
        var servers: [SeerrServiceServer] = []
        var sonarrServerCalls = 0
        var sonarrDetailCalls = 0

        func radarrServers() async throws -> [SeerrServiceServer] { servers }
        func radarrDetails(serverID: Int) async throws -> SeerrServiceDetails { throw Boom() }
        func sonarrServers() async throws -> [SeerrServiceServer] {
            sonarrServerCalls += 1
            return servers
        }
        func sonarrDetails(serverID: Int) async throws -> SeerrServiceDetails {
            sonarrDetailCalls += 1
            guard let sonarrDetailsToReturn else { throw Boom() }
            return sonarrDetailsToReturn
        }
    }

    private struct Boom: Error {}

    // MARK: - What may be submitted

    @Test func aReleasedMovieNeedsNoSelection() {
        let draft = SeerrRequestDraft(mediaType: .movie, tmdbID: 42, movieReleaseDate: .distantPast)
        #expect(draft.canSubmit)
        #expect(draft.movieReleaseWarning == nil)
        #expect(draft.seasonsPayload == nil)
    }

    @Test(arguments: [nil, Date.distantFuture])
    func aMovieBeforeReleaseWarnsAndCanBeRequested(_ date: Date?) async {
        let draft = SeerrRequestDraft(mediaType: .movie, tmdbID: 42, movieReleaseDate: date)
        let spy = CreateSpy()

        #expect(draft.canSubmit)
        #expect(draft.movieReleaseWarning != nil)
        #expect(await draft.submit(service: spy))
        #expect(draft.error == nil)
        #expect(spy.calls.map(\.tmdbID) == [42])
    }

    @Test func aSeriesWithNoSeasonPickedCannotBeSubmitted() {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42)
        prepareReleasedSeasons([1, 2], in: draft)
        #expect(draft.canSubmit == false)
        draft.toggle(1)
        #expect(draft.canSubmit)
    }

    /// Jellyseerr takes whole seasons and answers 202 for a payload it cannot place, so the payload
    /// carries exactly what was ticked, in order.
    @Test func theSeasonPayloadIsSortedAndOnlyWhatWasPicked() {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42)
        prepareReleasedSeasons([1, 2, 3], in: draft)
        draft.toggle(3)
        draft.toggle(1)
        #expect(draft.seasonsPayload == [1, 3])
    }

    // MARK: - Selection

    @Test func selectAllCoversEverySeasonAndClearingUndoesIt() {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42)
        prepareReleasedSeasons([1, 2, 3], in: draft)
        draft.selectAll()
        #expect(draft.allSeasonsSelected)
        #expect(draft.seasonsPayload == [1, 2, 3])
        draft.clearSelection()
        #expect(draft.allSeasonsSelected == false)
        #expect(draft.seasonsPayload == nil)
    }

    @Test func allSelectedIsFalseWhenAnotherSeasonBecomesAvailable() {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42)
        prepareReleasedSeasons([1, 2], in: draft)
        draft.selectAll()
        prepareReleasedSeasons([1, 2, 3], in: draft)
        #expect(draft.allSeasonsSelected == false)
    }

    @Test func togglingTwiceLeavesNothingBehind() {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42)
        prepareReleasedSeasons([1], in: draft)
        draft.toggle(1)
        draft.toggle(1)
        #expect(draft.selectedSeasons.isEmpty)
    }

    // MARK: - Preselection

    /// The sheet opens actionable: everything the server does not already have, or is not already
    /// fetching, starts ticked. A season that is there or on its way does not.
    @Test func seedingPreselectsWhatIsWorthRequesting() {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42)
        let statuses: [Int: SeerrMediaStatus?] = [
            1: nil,
            2: .available,
            3: .processing,
            4: .pending,
            5: .partiallyAvailable,
            6: .deleted,
            7: .unknown,
        ]
        prepareReleasedSeasons(Array(1...7), in: draft, status: { statuses[$0] ?? nil })
        #expect(draft.selectedSeasons == [1, 6, 7])
    }

    /// Nothing left to ask for: the sheet still opens (the options are worth seeing), but its primary
    /// action stays disabled instead of submitting an empty request.
    @Test func aFullyAvailableSeriesPreselectsNothing() {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42)
        prepareReleasedSeasons([1, 2], in: draft)
        #expect(draft.selectedSeasons.isEmpty)
        #expect(draft.canSubmit == false)
    }

    /// Reopening the sheet must not wipe a selection the user has already adjusted.
    @Test func seedingIsIdempotentOnceItRan() {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42)
        prepareReleasedSeasons([1, 2], in: draft, status: { _ in nil })
        draft.toggle(1)
        prepareReleasedSeasons([1, 2], in: draft, status: { _ in nil })
        #expect(draft.selectedSeasons == [2])
    }

    // MARK: - Episode release schedule

    @Test func theScheduleKeepsUpcomingAndPartiallyReleasedSeasonsDistinct() throws {
        let now = try #require(ISODateParser.parse("2026-06-12T12:00:00Z"))
        let first = try #require(ISODateParser.parse("2026-06-13T00:00:00Z"))
        let finale = try #require(ISODateParser.parse("2026-06-20T00:00:00Z"))
        let summary = season(1, episodeCount: 2, airDate: "2026-06-01")
        func release(_ dates: [String?]) -> SeerrSeasonRelease {
            .resolve(season: summary, detail: schedule(dates), now: now, timeZone: .gmt)
        }

        #expect(release(["2026-06-13", "2026-06-20"]) == .notStarted(firstEpisode: first))
        #expect(release(["2026-06-10", "2026-06-20"]) == .airing(finale: finale))
        #expect(release(["2026-06-10", "2026-06-12"]) == .complete)
    }

    @Test func anUnlistedFinaleAndInvalidDatesNeverClaimACompleteSeason() throws {
        let now = try #require(ISODateParser.parse("2026-06-12T12:00:00Z"))
        let summary = season(1, episodeCount: 3, airDate: "2026-06-01")
        func release(_ detail: SeerrSeasonDetail?) -> SeerrSeasonRelease {
            .resolve(season: summary, detail: detail, now: now, timeZone: .gmt)
        }

        #expect(release(schedule(["2026-06-10", "2026-06-20"])) == .airing(finale: nil))
        #expect(release(schedule(["2026-02-31", nil])) == .unconfirmed)
        #expect(release(nil) == .unconfirmed)
    }

    @Test func aCalendarAirDateBeginsOnTheViewersLocalDay() throws {
        let now = try #require(ISODateParser.parse("2026-06-12T06:00:00Z"))
        let timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let midnight = try #require(ISODateParser.parse("2026-06-12T07:00:00Z"))
        let summary = season(1, episodeCount: 1)
        let detail = schedule(["2026-06-12"])

        let before = SeerrSeasonRelease.resolve(season: summary, detail: detail, now: now, timeZone: timeZone)
        let onTheDay = SeerrSeasonRelease.resolve(season: summary, detail: detail, now: midnight, timeZone: timeZone)
        #expect(before == .notStarted(firstEpisode: midnight))
        #expect(onTheDay == .complete)
    }

    @Test func upcomingAndUndatedSeasonsCanBeSelectedAndPosted() async throws {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42)
        let spy = CreateSpy()
        let releases: [Int: SeerrSeasonRelease] = [
            1: .complete, 2: .airing(finale: .distantFuture),
            3: .notStarted(firstEpisode: .distantFuture), 4: .unconfirmed
        ]
        draft.prepareSeasons((1...4).map { season($0) }, preferredSeason: 3)
        #expect(!draft.canSubmit)
        draft.applySeasonReleases(releases, status: { _ in nil })
        #expect(draft.selectedSeasons == [3])
        #expect(draft.canSubmit)
        draft.toggle(3)
        #expect(draft.selectedSeasons.isEmpty)
        #expect(!draft.canSubmit)
        await #expect(throws: SeerrRequestError.noSeasonSelected) { try await draft.send(using: spy) }
        #expect(spy.calls.isEmpty)

        draft.prepareSeasons((1...4).map { season($0) }, preferredSeason: 2)
        draft.applySeasonReleases(releases, status: { _ in nil })
        #expect(draft.selectedSeasons == [2])
        #expect(draft.canSubmit)
        draft.selectAll()
        #expect(draft.allSeasonsSelected)
        #expect(await draft.submit(service: spy))
        #expect(spy.calls.map(\.seasons) == [[1, 2, 3, 4]])
    }

    // MARK: - Submitting

    @Test func submitSendsTheResolvedServerAndOptionsForAnAdmin() async throws {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42)
        draft.options.setRequester(try user(permissions: SeerrPermissions.admin.rawValue))
        draft.options.details = details()
        draft.options.profileID = 8
        draft.options.rootFolder = "/tv-4k"
        draft.options.tagIDs = [2, 1]
        prepareReleasedSeasons([1, 2], in: draft)
        draft.toggle(2)

        let spy = CreateSpy()
        let ok = await draft.submit(service: spy)

        #expect(ok)
        #expect(draft.didSubmit)
        #expect(draft.error == nil)
        #expect(spy.calls.count == 1)
        let call = spy.calls[0]
        #expect(call.mediaType == .tv)
        #expect(call.tmdbID == 42)
        #expect(call.seasons == [2])
        #expect(call.serverID == 3)
        #expect(call.profileID == 8)
        #expect(call.rootFolder == "/tv-4k")
        #expect(call.languageProfileID == nil)
        #expect(call.tags == [1, 2])

        draft.didCancelRequest()
        #expect(!draft.didSubmit)
    }

    @Test(arguments: [false, true])
    func nonAdminsSendTheirPreselectedTagWithoutProfileOrFolder(_ managesRequests: Bool) async throws {
        let config = taggedConfig([])
        config.sonarrDetailsToReturn = details(tags: [
            .init(id: 1, label: "quality"),
            .init(id: 12, label: "viewer"),
            .init(id: 13, label: "170-another-viewer"),
            .init(id: 14, label: "17-viewer")
        ], activeTags: [1])
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42)
        let permissions: SeerrPermissions = managesRequests ? .manageRequests : .request
        draft.options.setRequester(try user(permissions: permissions.rawValue))
        await draft.options.load(service: config, mediaType: .tv)
        draft.options.profileID = 8
        draft.options.rootFolder = "/tv-4k"
        prepareReleasedSeasons([1], in: draft)
        draft.toggle(1)

        #expect(!draft.options.canChooseQualityAndFolder)
        #expect(draft.selection.profileId == nil)
        #expect(draft.options.tagIDs == [1, 14])
        let spy = CreateSpy()
        #expect(await draft.submit(service: spy))
        let call = try #require(spy.calls.first)
        #expect(call.profileID == nil)
        #expect(call.rootFolder == nil)
        #expect(call.tags == [1, 14])
    }

    @Test func anAdministratorSendsTheirPreselectedTagAndCanChooseAFolder() async throws {
        let config = taggedConfig([1])
        config.sonarrDetailsToReturn = details(tags: [
            .init(id: 1, label: "quality"),
            .init(id: 14, label: "media-viewer")
        ])
        var requester = try user(permissions: SeerrPermissions.admin.rawValue)
        requester.jellyfinUsername = "Media-Viewer"
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42)
        draft.options.setRequester(requester)
        await draft.options.load(service: config, mediaType: .tv)
        draft.options.rootFolder = "/tv-4k"
        prepareReleasedSeasons([1], in: draft)
        draft.toggle(1)

        #expect(draft.options.canChooseQualityAndFolder)
        #expect(draft.options.tagIDs == [1, 14])
        let spy = CreateSpy()
        #expect(await draft.submit(service: spy))
        let call = try #require(spy.calls.first)
        #expect(call.rootFolder == "/tv-4k")
        #expect(call.tags == [1, 14])
    }

    @Test func aRefreshedAccountFillsInItsTagAndKeepsManualSelection() async throws {
        let config = taggedConfig([1])
        config.sonarrDetailsToReturn = details(tags: [
            .init(id: 1, label: "quality"),
            .init(id: 14, label: "media-viewer")
        ])
        var requester = try user(permissions: SeerrPermissions.request.rawValue)
        let options = await resolvedOptions(config)
        options.setRequester(requester)
        #expect(options.isRequesterTagMissing)
        #expect(options.tagIDs == [1])

        requester.jellyfinUsername = "media-viewer"
        options.setRequester(requester)
        #expect(!options.isRequesterTagMissing)
        #expect(options.tagIDs == [1, 14])

        options.tagIDs.remove(14)
        requester = try user(permissions: SeerrPermissions.admin.rawValue)
        requester.jellyfinUsername = "media-viewer"
        options.setRequester(requester)
        #expect(options.canChooseQualityAndFolder)
        #expect(options.tagIDs == [1])
    }

    @Test func theAccountTagMatchesLegacyLabelsAndAnExactManualName() throws {
        let requester = try user(permissions: 32)
        let legacy = SeerrTag(id: 2, label: "17 - previous display name")
        let manual = SeerrTag(id: 3, label: "VIEWER")
        let other = SeerrTag(id: 4, label: "170-viewer")
        #expect(SeerrRequestDefaults.requesterTag(for: requester, in: [other, manual, legacy]) == legacy)
        #expect(SeerrRequestDefaults.requesterTag(for: requester, in: [other, manual]) == manual)
        #expect(SeerrRequestDefaults.requesterTag(for: requester, in: [other]) == nil)
    }

    // MARK: - Routing left to Seerr (audit 2026-09-25 CL-2)

    private func resolvedOptions(_ config: ConfigSpy) async -> SeerrRequestOptions {
        let options = SeerrRequestOptions()
        await options.load(service: config, mediaType: .tv)
        return options
    }

    private func defaultConfig() -> ConfigSpy {
        let config = ConfigSpy()
        config.servers = [SeerrServiceServer(
            id: 3, name: "Sonarr", isDefault: true, is4k: false,
            activeProfileId: 7, activeDirectory: "/tv", activeLanguageProfileId: 9
        )]
        config.sonarrDetailsToReturn = details()
        return config
    }

    /// Any routing field Seerr receives is an override: it replaces the anime profile and folder, the
    /// Override Rules and the tier's default server. Untouched defaults therefore stay out of the body.
    @Test func untouchedDefaultsLeaveTheRoutingToSeerr() async {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42, options: await resolvedOptions(defaultConfig()))
        #expect(draft.options.profileID == 7)
        prepareReleasedSeasons([1], in: draft)
        draft.toggle(1)
        let spy = CreateSpy()
        _ = await draft.submit(service: spy)

        let call = spy.calls[0]
        #expect(call.serverID == nil)
        #expect(call.profileID == nil)
        #expect(call.rootFolder == nil)
        #expect(call.languageProfileID == nil)
    }

    @Test func onlyWhatTheAdministratorChangedIsSent() async throws {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42, options: await resolvedOptions(defaultConfig()))
        draft.options.setRequester(try user(permissions: SeerrPermissions.admin.rawValue))
        draft.options.profileID = 8
        prepareReleasedSeasons([1], in: draft)
        draft.toggle(1)
        let spy = CreateSpy()
        _ = await draft.submit(service: spy)

        let call = spy.calls[0]
        #expect(call.serverID == nil)
        #expect(call.profileID == 8)
        #expect(call.rootFolder == nil)
    }

    /// A stale configured profile would fail in Sonarr, so the validated fallback does go out.
    @Test func aValidatedFallbackIsOnlySentForAnAdmin() async throws {
        let config = defaultConfig()
        config.servers = [SeerrServiceServer(
            id: 3, name: "Sonarr", isDefault: true, is4k: false,
            activeProfileId: 999, activeDirectory: "/tv", activeLanguageProfileId: 9
        )]
        config.sonarrDetailsToReturn = details(activeProfileID: 999)
        let options = await resolvedOptions(config)
        #expect(options.profileIDPayload == nil)
        options.setRequester(try user(permissions: SeerrPermissions.request.rawValue))
        #expect(options.profileIDPayload == nil)
        options.setRequester(try user(permissions: SeerrPermissions.admin.rawValue))
        #expect(options.profileIDPayload == 7)
        #expect(options.rootFolderPayload == nil)
    }

    @Test func aSharedMovieSelectionLosesQualityOverridesWhenAdminRightsChange() throws {
        let options = SeerrRequestOptions(details: details(), profileID: 8, rootFolder: "/movies")
        let movie = SeerrRequestDraft(mediaType: .movie, tmdbID: 100, movieReleaseDate: .distantPast, options: options)
        options.setRequester(try user(permissions: 2))
        #expect(movie.selection.profileId == 8)
        options.setRequester(try user(permissions: 32))
        for id in [100, 101] {
            let draft = SeerrRequestDraft(mediaType: .movie, tmdbID: id, movieReleaseDate: .distantPast, options: options)
            let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(draft.selection)) as? [String: Any])
            #expect(object["profileId"] == nil)
            #expect(object["rootFolder"] == nil)
        }
    }

    @Test func sonarrCanCreateTheAccountTagAfterPreloading() async throws {
        let config = taggedConfig([1])
        let options = await resolvedOptions(config)
        options.setRequester(try user(permissions: 32))
        #expect(options.isRequesterTagMissing)
        #expect(options.tagsPayload == nil)
        config.sonarrDetailsToReturn = details(tags: [.init(id: 1, label: "kids"), .init(id: 14, label: "17-viewer")])
        await options.refreshMissingTag(service: config, mediaType: .tv)
        #expect(!options.isRequesterTagMissing)
        #expect(options.tagsPayload == [1, 14])
        options.tagIDs.remove(14)
        await options.refreshMissingTag(service: config, mediaType: .tv)
        #expect(config.sonarrDetailCalls == 2)
        #expect(options.tagIDs == [1])
    }

    @Test func anUnlistedSonarrAccountDoesNotBorrowATagOrLoseAnExplicitSelection() async throws {
        let config = taggedConfig([])
        let options = await resolvedOptions(config)
        options.setRequester(try user(permissions: 32))
        await options.refreshMissingTag(service: config, mediaType: .tv)
        #expect(options.isRequesterTagMissing)
        #expect(options.tagsPayload == nil)
        #expect(!options.isLoading)
        options.tagIDs = [2]
        config.sonarrDetailsToReturn = details(serverID: 999, tags: [.init(id: 88, label: "17-viewer")])
        await options.refreshMissingTag(service: config, mediaType: .tv)
        #expect(options.isRequesterTagMissing)
        config.sonarrDetailsToReturn = details(tags: [.init(id: 2, label: "german"), .init(id: 14, label: "17-viewer")])
        await options.refreshMissingTag(service: config, mediaType: .tv)
        #expect(!options.isRequesterTagMissing)
        #expect(options.tagsPayload == [2])
    }

    /// The request goes out without `is4k`, so the 4K default listed first must not be the server whose
    /// options are shown, or whose id is sent.
    @Test func theFourKDefaultIsNotTheStandardRequestsServer() {
        let uhd = SeerrServiceServer(id: 1, name: "4K", isDefault: true, is4k: true,
                                     activeProfileId: 1, activeDirectory: "/4k", activeLanguageProfileId: nil)
        let hd = SeerrServiceServer(id: 2, name: "HD", isDefault: true, is4k: false,
                                    activeProfileId: 2, activeDirectory: "/hd", activeLanguageProfileId: nil)
        #expect(SeerrRequestDefaults.chooseServer(from: [uhd, hd])?.id == 2)
    }

    /// Without a non-4K default Seerr would drop the request, so the server Mediaflow fell back to is named.
    @Test func aFallbackServerIsNamedInTheRequest() async {
        let config = defaultConfig()
        config.servers = [SeerrServiceServer(
            id: 3, name: "Sonarr", isDefault: false, is4k: false,
            activeProfileId: 7, activeDirectory: "/tv", activeLanguageProfileId: 9
        )]
        let options = await resolvedOptions(config)
        #expect(options.serverIDPayload == 3)
        #expect(options.profileIDPayload == nil)
    }

    private func taggedConfig(_ activeTags: [Int]) -> ConfigSpy {
        let config = defaultConfig()
        config.servers = [SeerrServiceServer(
            id: 3, name: "Sonarr", isDefault: true, is4k: false,
            activeProfileId: 7, activeDirectory: "/tv", activeLanguageProfileId: 9,
            activeTags: activeTags
        )]
        return config
    }

    /// Seerr puts the instance's default tags on every request, so the picker has to open with them
    /// ticked instead of reading "None" (upstream #228). Left alone they stay out of the body, which
    /// keeps Seerr's Override Rules free to add theirs.
    @Test func theInstanceDefaultTagsOpenTickedAndAreNotSent() async {
        let options = await resolvedOptions(taggedConfig([2]))
        #expect(options.tagIDs == [2])
        #expect(options.tagsPayload == nil)
    }

    @Test func changedTagsAreSent() async {
        let options = await resolvedOptions(taggedConfig([2]))
        options.tagIDs.insert(1)
        #expect(options.tagsPayload == [1, 2])
    }

    /// A default tag deleted in Sonarr would tick no row, so it does not count.
    @Test func aDefaultTagTheInstanceNoLongerHasIsDropped() async {
        let options = await resolvedOptions(taggedConfig([2, 99]))
        #expect(options.tagIDs == [2])
    }

    /// Older Jellyseerr has no tags field, so "no tags" has to be absent, not an empty array.
    @Test func noTagsMeansNoTagsField() async {
        let draft = SeerrRequestDraft(mediaType: .movie, tmdbID: 7, movieReleaseDate: .distantPast)
        draft.options.details = details()
        let spy = CreateSpy()
        _ = await draft.submit(service: spy)
        #expect(spy.calls[0].tags == nil)
        #expect(spy.calls[0].seasons == nil)
    }

    @Test func aFailedSubmitKeepsTheDraftAndSurfacesTheMessage() async {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42)
        prepareReleasedSeasons([1], in: draft)
        draft.toggle(1)
        let spy = CreateSpy()
        spy.throwsOnCreate = SeerrRequestError.noSeasonsAvailable

        let ok = await draft.submit(service: spy)

        #expect(ok == false)
        #expect(draft.didSubmit == false)
        #expect(draft.error != nil)
        #expect(draft.isSubmitting == false)
        #expect(draft.selectedSeasons == [1])
    }

    @Test func submitRefusesWhenNothingIsPicked() async {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42)
        prepareReleasedSeasons([1], in: draft)
        let spy = CreateSpy()
        let ok = await draft.submit(service: spy)
        #expect(ok == false)
        #expect(spy.calls.isEmpty)
    }

    // MARK: - Options

    /// Jellyseerr's `activeProfileId` can be stale; the resolved default has to exist in the profile
    /// list the server actually returned, or the request ships an id Sonarr rejects.
    @Test func loadingOptionsValidatesTheServerDefaults() async {
        let config = ConfigSpy()
        config.servers = [SeerrServiceServer(
            id: 3, name: "Sonarr", isDefault: true, is4k: false,
            activeProfileId: 999, activeDirectory: "/gone", activeLanguageProfileId: 9
        )]
        config.sonarrDetailsToReturn = details(activeProfileID: 999, activeDirectory: "/gone")

        let options = SeerrRequestOptions()
        await options.load(service: config, mediaType: .tv)

        #expect(options.profileID == 7)
        #expect(options.rootFolder == "/tv")
        #expect(options.details != nil)
        #expect(options.isLoading == false)
    }

    /// The collection page is handed the options the pushing detail page already resolved; resolving
    /// them again is two more round trips against a live Radarr for no new answer.
    @Test func seededOptionsAreNotResolvedAgain() async {
        let config = ConfigSpy()
        config.sonarrDetailsToReturn = details()
        let options = SeerrRequestOptions(details: details(), profileID: 8, rootFolder: "/tv-4k")

        await options.load(service: config, mediaType: .tv)

        #expect(config.sonarrServerCalls == 0)
        #expect(config.sonarrDetailCalls == 0)
        #expect(options.profileID == 8)
    }

    /// A Seerr without a configured Sonarr must leave the request submittable on server defaults, not
    /// wedge the sheet in its loading state.
    @Test func aServerlessSeerrLeavesTheOptionsEmptyAndDone() async {
        let config = ConfigSpy()
        let options = SeerrRequestOptions()
        await options.load(service: config, mediaType: .tv)
        #expect(options.details == nil)
        #expect(options.isLoading == false)
    }
}

@MainActor
struct SeerrQueueTests {
    private func snapshot(_ partial: Bool = true, tv: Int? = 2, limit: Int = 2) -> SeerrQueueSnapshot {
        func row(_ type: SeerrMediaType, _ id: Int, _ state: String = "waiting") -> SeerrQueueSnapshot.Entry {
            .init(id: UUID(), commandId: UUID(), mediaType: type, mediaId: id,
                  seasons: type == .tv ? [1] : nil, title: .init(name: "Preview", year: nil, posterPath: nil),
                  state: state, reason: nil)
        }
        let quota = SeerrQueueSnapshot.Quota(movie: .init(limit: 4, remaining: 3, days: 12),
            tv: tv.map { .init(limit: limit, remaining: $0, days: 9) })
        return .init(binding: "sample", seerrUserId: 7, version: 3, sentVersion: 0,
            partialRequestsEnabled: partial, quota: quota,
            entries: [row(.movie, 1), row(.movie, 2), row(.tv, 3, "attention"), row(.tv, 4)], events: [])
    }

    @Test func queueReservesEarlierSlotsAndKeepsIndependentOrders() {
        let data = snapshot()
        #expect(data.immediate(.movie, count: 4) == 1)
        #expect(data.immediate(.tv, count: 2) == 1)
        #expect(data.previews.map(\.mediaId) == [4, 1])
        #expect(data.position(data.entries[1]) == 2)
        #expect(data.position(data.entries[3]) == 1)
        #expect(snapshot(false).immediate(.tv, count: 2) == 0)
        #expect(snapshot(false).immediate(.tv, count: 2, groups: [1, 1]) == 1)
        #expect(snapshot(false).immediate(.tv, count: 3, groups: [2, 1]) == 0)
        #expect(snapshot(tv: nil).immediate(.tv, count: 1) == nil)
        #expect(snapshot(tv: 0).immediate(.tv, count: 1) == 0)
        #expect(snapshot(tv: 0, limit: 0).immediate(.tv, count: 10) == 10)
        #expect(QueueText.numbers([1, 2, 4, 6, 7, 8]) == "1–2, 4, 6–8")
    }

    @Test func reorderingUsesVisiblePositionsAndNeverCrossesLockedRows() {
        let data = snapshot()
        let movies = data.rows(.movie)
        let a = movies[0], b = movies[1]
        let c = data.rows(.tv)[0]
        let locked = SeerrQueueSnapshot.Entry(id: UUID(), commandId: UUID(), mediaType: .movie, mediaId: 99,
            seasons: nil, title: a.title, state: "sending", reason: nil)
        #expect(SeerrQueueSnapshot.movePosition(in: movies, source: a.id, before: nil) == 2)
        #expect(SeerrQueueSnapshot.movePosition(in: movies, source: b.id, before: a.id) == 1)
        #expect(SeerrQueueSnapshot.movePosition(in: movies, source: a.id, before: b.id) == nil)
        #expect(SeerrQueueSnapshot.movePosition(in: [a, locked, b], source: b.id, before: a.id) == nil)
        #expect(SeerrQueueSnapshot.movePosition(in: [a, c], source: a.id, before: nil) == nil)
        #expect(SeerrQueueSnapshot.movePosition(in: data.rows(.tv), source: c.id, before: nil) == nil)
    }

    @Test func rollingEstimatesUseOnlyMatchingHistoryAndRecalculateAfterMoves() throws {
        let now = try #require(ISODateParser.parse("2026-06-05T00:00:00Z"))
        let sample = snapshot()
        let movies = sample.rows(.movie)
        let request = try JSONDecoder().decode([SeerrRequest].self, from: Data("""
        [
          {"id":1,"type":"movie","status":2,"requestedBy":{"id":7},"createdAt":"2026-06-04T00:00:00Z"},
          {"id":2,"type":"movie","status":3,"requestedBy":{"id":7},"createdAt":"2026-06-04T04:00:00Z"},
          {"id":3,"type":"movie","status":2,"requestedBy":{"id":7},"ignoreQuota":true,"createdAt":"2026-06-04T06:00:00Z"},
          {"id":4,"type":"movie","status":2,"requestedBy":{"id":9},"createdAt":"2026-06-04T08:00:00Z"},
          {"id":5,"type":"tv","status":5,"requestedBy":{"id":7},"createdAt":"2026-06-03T07:00:00Z",
            "seasons":[{"id":1,"seasonNumber":1},{"id":2,"seasonNumber":2}]}
        ]
        """.utf8))
        func schedule(_ rows: [SeerrQueueSnapshot.Entry]) -> SeerrQueueSnapshot {
            .init(binding: "sample", seerrUserId: 7, version: 3, sentVersion: 0, partialRequestsEnabled: true,
                  quota: .init(movie: .init(limit: 1, remaining: 0, days: 2, used: 1),
                               tv: .init(limit: 2, remaining: 0, days: 3, used: 2)),
                  entries: rows, events: [])
        }
        let data = schedule(sample.entries)
        let dates = data.submissionDates(.movie, requests: request, now: now)
        #expect(dates[movies[0].id] == ISODateParser.parse("2026-06-06T00:00:00Z"))
        #expect(dates[movies[1].id] == ISODateParser.parse("2026-06-08T00:00:00Z"))
        let reordered = schedule(movies.reversed()).submissionDates(.movie, requests: request, now: now)
        #expect(reordered[movies[0].id] == dates[movies[1].id])
        let television = data.submissionDates(.tv, requests: request, now: now)
        #expect(television.count == 1)
        #expect(television[data.rows(.tv)[0].id] == ISODateParser.parse("2026-06-06T07:00:00Z"))
        #expect(data.submissionDates(.movie, requests: [], now: now).isEmpty)
        #expect(sample.submissionDates(.movie, requests: request, now: now).isEmpty)
    }

    @Test func deliveryFiltersPausedStaleAndOtherSeasonsAndPrefersActiveTransfer() throws {
        let now = try #require(ISODateParser.parse("2026-06-05T00:00:00Z"))
        let info = try JSONDecoder().decode(SeerrRequestMedia.self, from: Data("""
        {"tmdbId":33,"downloadStatus":[
          {"status":"paused","estimatedCompletionTime":"2026-06-05T00:02:00Z","episode":{"seasonNumber":1,"episodeNumber":1}},
          {"status":"downloading","estimatedCompletionTime":"2026-06-04T03:02:00Z","episode":{"seasonNumber":1,"episodeNumber":2}},
          {"status":"downloading","estimatedCompletionTime":"2026-06-05T00:03:00Z","episode":{"seasonNumber":2,"episodeNumber":3}},
          {"status":"downloading","estimatedCompletionTime":"2026-06-05T00:07:00Z","episode":{"seasonNumber":1,"episodeNumber":5}},
          {"status":"downloading","estimatedCompletionTime":"2026-06-05T00:05:00Z","episode":{"seasonNumber":1,"episodeNumber":4}}
        ],"downloadStatus4k":[{"status":"downloading","estimatedCompletionTime":"2026-06-05T00:09:00Z"}]}
        """.utf8))
        let series = try JSONDecoder().decode(SeerrTVDetail.self, from: Data("""
        {"id":33,"name":"Show","nextEpisodeToAir":{"id":7,"seasonNumber":1,"episodeNumber":6,"airDate":"2026-06-20"}}
        """.utf8))
        let eta = try #require(ISODateParser.parse("2026-06-05T00:05:00Z"))
        let filmETA = try #require(ISODateParser.parse("2026-06-05T00:09:00Z"))
        let airDate = try #require(SeerrSeasonRelease.airDate("2026-06-20"))
        #expect(SeerrDelivery.next(.tv, seasons: [1], downloads: info.downloadStatus, movie: nil, series: series, now: now) == .download(eta, episode: 4))
        #expect(SeerrDelivery.next(.movie, seasons: nil, downloads: info.downloadStatus4k, movie: nil, series: nil, now: now) == .download(filmETA, episode: nil))
        #expect(SeerrDelivery.next(.tv, seasons: [1], downloads: nil, movie: nil, series: series, now: now) == .episodeRelease(airDate, episode: 6))
        #expect(SeerrDelivery.next(.tv, seasons: [3], downloads: info.downloadStatus, movie: nil, series: series, now: now) == nil)
    }

    @Test func queuedSeasonCannotBeReconfirmed() throws {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 1)
        let seasons = (1...3).map { SeerrSeason(id: $0, seasonNumber: $0, name: nil, overview: nil,
                                                 episodeCount: 1, airDate: nil, posterPath: nil) }
        draft.prepareSeasons(seasons, preferredSeason: nil)
        draft.applySeasonReleases([1: .complete, 2: .complete, 3: .complete], status: { _ in nil })
        draft.updateQueuedSeasons([2])
        draft.selectAll()
        draft.toggle(2)
        #expect(draft.selection.seasons == [1,3])
        let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(draft.selection)) as? [String:Any]
        #expect(payload?["rootFolder"] == nil)
        #expect(payload?["tags"] == nil)
        #expect(payload?["userId"] == nil)
        #expect(payload?["ignoreQuota"] == nil)
        draft.updateQueuedSeasons([])
        draft.selectAll()
        #expect(draft.selection.seasons == [1,2,3])
    }

    @Test func immediateApprovalsAreSilentWithoutHidingOtherResults() throws {
        let command = UUID()
        let other = UUID()
        func event(_ id: Int, _ status: SeerrRequestStatus, commandID: UUID, reason: String = "sent") -> SeerrQueueSnapshot.Event {
            .init(id: UUID(), commandId: commandID, name: "Title \(id)", mediaType: id == 2 ? .tv : .movie,
                  mediaId: id, seasons: id == 2 ? [1] : nil, reason: reason, requestId: id, status: status.rawValue)
        }
        func result(_ events: [SeerrQueueSnapshot.Event]) -> String? {
            QueueText.result(.init(binding: "sample", seerrUserId: 7, version: 1, sentVersion: 1,
                                   partialRequestsEnabled: true, quota: nil, entries: [], events: events),
                             command: command)
        }

        let approved = event(1, .approved, commandID: command)
        let show = event(2, .approved, commandID: command)
        #expect(result([approved]) == nil)
        #expect(result([show, approved, event(3, .pendingApproval, commandID: other)]) == nil)
        let mixed = try #require(result([approved, show, event(4, .pendingApproval, commandID: command)]))
        #expect(mixed.contains("Title 4") && !mixed.contains("Title 1") && !mixed.contains("Title 2"))
        #expect(result([event(1, .approved, commandID: command, reason: "existing")]) != nil)
        #expect(result([event(5, .approved, commandID: other)]) == QueueText.text("duplicate"))
    }

    @Test func resultExplainsTheFailedReleaseForEachTitleAndSeason() throws {
        let command = UUID()
        let movie = SeerrMedia.stub(tmdbID: 11, mediaType: .movie)
        let series = SeerrMedia.stub(tmdbID: 11, mediaType: .tv)
        let snapshot = SeerrQueueSnapshot(binding: "sample", seerrUserId: 7, version: 1, sentVersion: 0,
            partialRequestsEnabled: true, quota: nil, entries: [], events: [
                .init(id: UUID(), commandId: command, name: "#11", mediaType: .tv, mediaId: 11,
                      seasons: [3, 1, 2], reason: "release", requestId: nil, status: nil),
                .init(id: UUID(), commandId: command, name: "#11", mediaType: .movie, mediaId: 11,
                      seasons: nil, reason: "release", requestId: nil, status: nil)
            ])
        let text = try #require(QueueText.result(snapshot, command: command, titles: [movie: "Sinners", series: "Reacher"]))
        #expect(text.contains("Sinners — " + QueueText.text("release.movie")))
        #expect(text.contains("Reacher · " + QueueText.text("seasons") + " 1–3 — " + QueueText.text("release.tv")))
        #expect(!text.contains("#11"))
        #expect(QueueText.result(snapshot, command: command)?.contains("#11") == false)
        #expect(QueueText.name("#Alive", kind: .movie, id: 11) == "#Alive")
        #expect(QueueText.name("  ", kind: .tv, id: 11) == QueueText.mediaLabel(.tv))
    }
}

#if os(iOS)
import SwiftUI
import UIKit
#endif

extension SeerrQueueTests {
    private final class QueueWire: HTTPClientProtocol, @unchecked Sendable {
        var supported = true
        var route = "https://seerr.example.invalid/prefix"
        var offline = false
        var hook: (() -> Void)?
        var commands: [String] = []
        var batches: [[Int]] = []
        var conflict = false
        var sendAll = false
        var sentStatus = SeerrRequestStatus.pendingApproval
        var oldBatchRejection = false
        var reads = 0

        func requestData(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
            throw APIError.invalidResponse
        }
        func request(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws {
            throw APIError.invalidResponse
        }
        func request<T: Decodable>(baseURL: URL, endpoint: APIEndpoint, headers: [String: String], responseType: T.Type) async throws -> T {
            let payload: Data
            switch endpoint.path {
            case "/Mediaflow/v1/capabilities":
                payload = try JSONSerialization.data(withJSONObject: ["apiVersion": 1,
                    "features": supported ? ["seerrRequestQueueV1"] : []])
            case "/Mediaflow/v1/seerr":
                payload = try JSONSerialization.data(withJSONObject: ["url": route])
            case "/Mediaflow/v1/seerr/queue":
                #expect(endpoint.requiresAuth && !endpoint.followsRedirects && endpoint.bypassesResponseCache)
                #expect(endpoint.queryItems?.first?.value == "7")
                if let body = endpoint.body {
                    let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(body)) as? [String: Any])
                    #expect(json["userId"] == nil && json["url"] == nil)
                    commands.append(try #require(json["commandId"] as? String))
                    if conflict { throw APIError.httpError(statusCode: 409, data: nil) }
                    if let requests = json["requests"] as? [[String:Any]] {
                        batches.append(requests.compactMap { $0["mediaId"] as? Int })
                    }
                } else { reads += 1 }
                if offline { throw APIError.serverUnreachable }
                hook?()
                let entries: [[String:Any]] = (1...9).map { n in
                    ["id": UUID().uuidString, "commandId": UUID().uuidString, "mediaType": n == 9 ? "movie" : "tv",
                     "mediaId": n, "state": "waiting", "title": ["name": "Title \(n)"], "seasons": [1]]
                }
                var events: [[String: Any]] = []
                if sendAll, let command = commands.last, let batch = batches.last {
                    for id in batch {
                        if oldBatchRejection {
                            events.append(["id": UUID().uuidString, "commandId": command, "mediaType": "movie",
                                           "mediaId": id, "name": "#\(id)", "reason": "release"])
                            continue
                        }
                        events.append(["id": UUID().uuidString, "commandId": command, "mediaType": "movie",
                                       "mediaId": id, "name": "Film \(id)", "reason": "sent", "requestId": id, "status": sentStatus.rawValue])
                    }
                }
                payload = try JSONSerialization.data(withJSONObject: [
                    "binding": "sample", "seerrUserId": 7, "version": 1, "sentVersion": events.count,
                    "partialRequestsEnabled": true, "entries": sendAll ? [] : entries, "events": events
                ])
            default: throw APIError.invalidResponse
            }
            return try JSONDecoder().decode(responseType, from: payload)
        }
    }

    private func session(_ wire: QueueWire) throws -> (DependencyContainer, AppState) {
        let server = JellyfinServer(id: UUID().uuidString, name: "Fixture", internalURL: nil,
                                    externalURL: URL(string: "https://jellyfin.example.invalid"))
        let user = JellyfinUser(id: UUID().uuidString, name: "Viewer", serverID: server.id,
                                hasPassword: false, primaryImageTag: nil, policy: nil)
        let defaults = UserDefaults(suiteName: "QueueTest." + UUID().uuidString)!
        let deps = DependencyContainer(keychainService: InMemoryKeychain(), httpClient: wire, defaults: defaults)
        let state = AppState()
        deps.appState = state
        try deps.saveSession(server: server, user: user, token: UUID().uuidString, password: nil)
        state.setAuthenticated(server: server, user: user)
        let actor = try JSONDecoder().decode(SeerrUser.self, from: Data(
            #"{"id":7,"jellyfinUserId":"\#(user.id)","permissions":32}"#.utf8))
        let url = URL(string: "https://seerr.example.invalid/prefix")!
        let catalog = SeerrServer(url: url)
        deps.seerrClient.serverID = catalog.id
        deps.seerrClient.baseURL = url
        let settings = SeerrPublicSettings(localLogin: true, mediaServerLogin: true, mediaServerType: 2, cacheImages: true)
        state.setSeerrConnected(server: catalog, user: actor, publicSettings: settings, for: deps.activeProfileRef())
        return (deps, state)
    }

    @Test func unsupportedAndUnrelatedServersStayDirect() async throws {
        for supported in [true, false] {
            let http = QueueWire()
            http.supported = supported
            if supported { http.route = "https://other.example.invalid" }
            let (deps, state) = try session(http)
            defer { withExtendedLifetime(state) {} }
            await deps.seerrQueue.refresh()
            #expect(deps.seerrQueue.isDirect && deps.seerrQueue.ready)
            #expect(http.reads == 0 && http.commands.isEmpty)
        }
    }

    @Test func offlineQueueRetainsStateAndCommand() async throws {
        let http = QueueWire()
        let (deps, state) = try session(http)
        defer { withExtendedLifetime(state) {} }
        let queue = deps.seerrQueue
        await queue.refresh()
        #expect(queue.snapshot?.entries.count == 9)
        #expect(http.commands.isEmpty)
        http.offline = true
        await #expect(throws: QueueFailure.self) { try await queue.submit([.init(mediaType: .movie, mediaId: 321)]) }
        #expect(!queue.isDirect && !queue.ready && queue.canRetry)
        #expect(queue.snapshot?.entries.count == 9)
        http.offline = false
        await queue.retry()
        #expect(http.commands.count == 2 && Set(http.commands).count == 1)
        #expect(!queue.canRetry && queue.ready)
        http.hook = { state.disconnectSeerr() }
        await queue.refresh()
        #expect(queue.snapshot == nil)
    }

    @Test func approvedSelectionClearsWithoutResultPopup() async throws {
        let wire = QueueWire()
        wire.sendAll = true
        wire.sentStatus = .approved
        let (deps, state) = try session(wire)
        defer { withExtendedLifetime(state) {} }
        let queue = deps.seerrQueue
        await queue.refresh()
        queue.stage(.init(mediaType: .movie, mediaId: 14), title: "Film 14")
        await queue.confirmSelection()
        #expect(wire.batches == [[14]])
        #expect(queue.picks.isEmpty && queue.selectionSummary == nil && !queue.hasContent)
    }

    @Test func selectionResultSurvivesAnImmediatelyEmptiedQueue() async throws {
        let wire = QueueWire()
        wire.sendAll = true
        let (deps, state) = try session(wire)
        defer { withExtendedLifetime(state) {} }
        let queue = deps.seerrQueue
        await queue.refresh()
        queue.stage(.init(mediaType: .movie, mediaId: 14), title: "Film 14")
        queue.stage(.init(mediaType: .movie, mediaId: 15), title: "Film 15")
        #expect(wire.commands.isEmpty)
        await queue.confirmSelection()
        #expect(wire.batches == [[14, 15]])
        #expect(queue.snapshot?.entries.isEmpty == true && queue.picks.isEmpty)
        #expect(queue.hasContent && queue.selectionSummary?.contains("Film 15") == true)
        #expect(queue.selectionSummary?.contains(QueueText.text("pending")) == true)
        queue.dismissSummary()
        #expect(!queue.hasContent)
    }

    @Test func collectionExcludesStagedAndWaitingFilmsAndPreservesOrder() async throws {
        let wire = QueueWire()
        let (deps, state) = try session(wire)
        defer { withExtendedLifetime(state) {} }
        let queue = deps.seerrQueue
        await queue.refresh()
        queue.stage(.init(mediaType: .movie, mediaId: 12), title: "Film 12")
        let plan = [9, 12, 14, 13, 14].map { SeerrCollectionRequestPlan.Movie(id: $0, releaseDate: .distantPast) }
        let movies = queue.missingMovies(plan)
        #expect(movies.map(\.id) == [14, 13])
        _ = try await queue.submit(movies.map { .init(mediaType: .movie, mediaId: $0.id) })
        #expect(wire.batches == [[12, 14, 13]])
    }

    @Test func oldPluginBatchKeepsBothTitlesThroughRetryAndForgetsThemAtLogout() async throws {
        let wire = QueueWire()
        wire.sendAll = true
        wire.oldBatchRejection = true
        let (deps, state) = try session(wire)
        let queue = deps.seerrQueue
        await queue.refresh()
        queue.stage(.init(mediaType: .movie, mediaId: 1400837), title: "Чужая мама")
        wire.offline = true
        await #expect(throws: QueueFailure.self) {
            try await queue.submit([.init(mediaType: .movie, mediaId: 1233413)]) { _ in "Грешники" }
        }
        wire.offline = false
        await queue.retry()
        let message = try #require(queue.selectionSummary)
        #expect(message.contains("Чужая мама") && message.contains("Грешники"))
        #expect(!message.contains("#") && !message.contains("1400837") && !message.contains("1233413"))
        state.disconnectSeerr()
        #expect(queue.titles.isEmpty && queue.selectionSummary == nil)
    }

    @Test func conflictRefreshesOrderWithoutReplayingMove() async throws {
        let wire = QueueWire()
        let (deps, state) = try session(wire)
        defer { withExtendedLifetime(state) {} }
        let queue = deps.seerrQueue
        await queue.refresh()
        let row = try #require(queue.snapshot?.rows(.tv).last)
        wire.conflict = true
        await queue.edit(row, position: 1)
        #expect(queue.error == QueueText.reason("changed") && !queue.canRetry)
        #expect(wire.reads == 2 && wire.commands.count == 1)
        await queue.retry()
        #expect(queue.ready && wire.reads == 3 && wire.commands.count == 1)
    }

    #if os(iOS)
    @Test func requestOptionsShowExtraRowsOnlyForAdmins() throws {
        let (deps, state) = try session(QueueWire())
        let details = SeerrServiceDetails(
            server: .init(id: 1, name: "Sonarr", isDefault: true, is4k: false, activeProfileId: 7,
                          activeDirectory: "/tv", activeLanguageProfileId: nil),
            profiles: [.init(id: 7, name: "HD")], rootFolders: [.init(id: 1, path: "/tv", freeSpace: nil)],
            languageProfiles: nil, tags: [.init(id: 8, label: "7-viewer")]
        )
        func height(_ permissions: Int, width: CGFloat) throws -> CGFloat {
            let options = SeerrRequestOptions(details: details, profileID: 7, rootFolder: "/tv")
            options.setRequester(try JSONDecoder().decode(SeerrUser.self, from: Data(
                #"{"id":7,"permissions":\#(permissions)}"#.utf8)))
            #expect(options.tagIDs == [8])
            let view = SeerrRequestOptionsForm(options: options, mediaType: .tv)
                .environment(\.dependencies, deps).environment(\.appState, state)
            let size = UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 1000))
            #expect(size.width <= width + 1)
            return size.height
        }
        for width: CGFloat in [375, 1024] {
            let viewer = try height(32, width: width)
            let manager = try height(32 | 16, width: width)
            let admin = try height(2, width: width)
            #expect(viewer > 0 && viewer == manager)
            #expect(admin > viewer)
        }
    }

    @Test func personalHistoryRendersFilmAndSeasonMetadataThroughSeerr() async throws {
        let wire = QueueWire()
        wire.sendAll = true
        let (deps, state) = try session(wire)
        await deps.seerrQueue.refresh()
        let vm = CatalogViewModel(discoverService: deps.seerrDiscoverService,
            requestService: deps.seerrRequestService, mediaService: deps.seerrMediaService, requestAccess: .personal(7))
        let decode = JSONDecoder()
        let inputs = [
            #"{"id":1,"type":"movie","createdAt":"2026-12-24T05:10:30Z","media":{"tmdbId":1,"status":5},"status":5}"#,
            #"{"id":2,"type":"tv","createdAt":"2026-12-22T13:21:30Z","media":{"tmdbId":2,"status":2},"seasons":[{"id":3,"seasonNumber":3}],"status":1}"#,
            #"{"id":3,"type":"movie","createdAt":"2026-12-21T11:10:12Z","media":{"tmdbId":3,"status":2},"status":2}"#
        ]
        vm.myRequests = try inputs.map { try decode.decode(SeerrRequest.self, from: Data($0.utf8)) }
        vm.requestMovieDetails[1] = try decode.decode(SeerrMovieDetail.self, from: Data(
            #"{"id":1,"title":"Грешники","posterPath":"/cover0.jpg","releaseDate":"2025-01-01"}"#.utf8))
        vm.requestTVDetails[2] = try decode.decode(SeerrTVDetail.self, from: Data(
            #"{"id":2,"name":"Ричер","posterPath":"/cover1.jpg","firstAirDate":"2022-01-01"}"#.utf8))
        vm.requestMovieDetails[3] = try decode.decode(SeerrMovieDetail.self, from: Data(
            #"{"id":3,"title":"Чужая мама","posterPath":"/cover2.jpg","releaseDate":"2026-01-01"}"#.utf8))
        #expect(QueueText.metadata(.tv, year: vm.year(for: vm.myRequests[1]), seasons: [3])
                == QueueText.text("season") + " 3 · 2022")
        #expect(QueueText.metadata(.movie, year: vm.year(for: vm.myRequests[0]), seasons: nil)
                == QueueText.mediaLabel(.movie) + " · 2025")
        for (index, request) in vm.myRequests.enumerated() {
            let poster = try #require(vm.posterURL(for: request, using: deps.seerrImageURLs))
            #expect(SeerrImageURL.isProxyURL(poster) && poster.path.hasPrefix("/prefix/imageproxy/"))
            #expect(poster.lastPathComponent == "cover\(index).jpg")
            let row = SeerrRequestRow(request: request, title: vm.title(for: request),
                                      year: vm.year(for: request), posterURL: poster, onSelect: {})
                .environment(\.dependencies, deps).environment(\.appState, state)
            for width: CGFloat in [288, 358, 460] {
                let size = UIHostingController(rootView: row).sizeThatFits(in: CGSize(width: width, height: 800))
                #expect(size.width <= width + 1 && size.height >= 120)
            }
        }
    }

    @Test func queueCanRenderWithoutSentRequests() async throws {
        let (deps, state) = try session(QueueWire())
        await deps.seerrQueue.refresh()
        let vm = CatalogViewModel(discoverService: deps.seerrDiscoverService,
            requestService: deps.seerrRequestService, mediaService: deps.seerrMediaService)
        #expect(vm.myRequests.isEmpty && deps.seerrQueue.hasContent)
        let view = VStack {
            QueueShelf(viewModel: vm, open: {}, select: { _ in })
            SeerrQueueBlock(viewModel: vm)
        }.environment(\.dependencies, deps).environment(\.appState, state)
        let controller = UIHostingController(rootView: view)
        for width in [375, 1024] {
            let size = controller.sizeThatFits(in: CGSize(width: width, height: 1600))
            #expect(size.height > 300)
            #expect(size.width <= CGFloat(width) + 1)
        }
    }
    #endif
}

#if os(iOS)
/// Change the destination in a mounted hierarchy, as a second external link can do.
/// Checking the season endpoint also catches reuse of a draft indexed by season number.
nonisolated final class CatalogDetailTransitionTests: XCTestCase {
    @MainActor @Observable fileprivate final class Selection {
        var media = SeerrMedia.stub(tmdbID: 42, mediaType: .tv)
    }

    private struct Page: View {
        let selection: Selection
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.dependencies) private var dependencies

        var body: some View {
            // A standalone hosting window does not inherit MediaflowWindowTheme.
            let theme = dependencies.appearancePreferences.resolvedTheme(for: colorScheme)
            CatalogDetailView(media: selection.media)
                .environment(\.appearanceTheme, theme)
                .tint(theme.palette.control.color)
        }
    }

    @MainActor
    func testReplacesSeriesWithMovieAndThenAnotherSeriesInPlace() async throws {
        let suite = "CatalogDetailTransition-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CatalogDetailFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let http = HTTPClient(session: session, recordsDiagnostics: false)
        let dependencies = DependencyContainer(httpClient: http, seerrHTTPClient: http, defaults: defaults)
        let app = AppState()
        dependencies.appState = app
        dependencies.seerrClient.baseURL = URL(string: "https://catalog.fixture.test")
        CatalogDetailFixture.received.withLock { $0.removeAll() }
        let selection = Selection()
        let root = NavigationStack { Page(selection: selection) }
        .environment(\.appState, app)
        .environment(\.dependencies, dependencies)
        .environment(\.locale, Locale(identifier: "ru"))

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: root)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previous?.makeKey()
        }
        for (item, path, title) in [
            (selection.media, "/api/v1/tv/42/season/1", "Series A"),
            (SeerrMedia.stub(tmdbID: 42, mediaType: .movie), "/api/v1/movie/42", "Movie"),
            (SeerrMedia.stub(tmdbID: 43, mediaType: .tv), "/api/v1/tv/43/season/1", "Series B")
        ] {
            selection.media = item
            let deadline = ContinuousClock.now + .seconds(8)
            while !CatalogDetailFixture.received.withLock({ $0.contains(path) }) {
                guard ContinuousClock.now < deadline else {
                    return XCTFail("No fresh detail request for \(path)")
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            try await Task.sleep(for: .milliseconds(350))
            let bounds = host.view.bounds
            let image = UIGraphicsImageRenderer(bounds: bounds).image { _ in
                XCTAssertTrue(host.view.drawHierarchy(in: bounds, afterScreenUpdates: true))
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = title
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}

private nonisolated final class CatalogDetailFixture: URLProtocol, @unchecked Sendable {
    static let received = Mutex(Set<String>())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200,
                                                                   httpVersion: nil, headerFields: nil) else { return }
        let json: String
        switch url.path {
        case "/api/v1/tv/42":
            json = #"{"id":42,"name":"Гарри Поттер","seasons":[{"id":7,"seasonNumber":1,"episodeCount":1}]}"#
        case "/api/v1/tv/43":
            json = #"{"id":43,"name":"Другой сериал","seasons":[{"id":8,"seasonNumber":1,"episodeCount":1}]}"#
        case "/api/v1/tv/42/season/1":
            json = #"{"id":7,"seasonNumber":1,"episodes":[{"id":71,"episodeNumber":1,"seasonNumber":1,"name":"Первая серия о Гарри"}]}"#
        case "/api/v1/tv/43/season/1":
            json = #"{"id":8,"seasonNumber":1,"episodes":[{"id":81,"episodeNumber":1,"seasonNumber":1,"name":"Эпизод другого сериала"}]}"#
        case "/api/v1/movie/42":
            json = #"{"id":42,"title":"Знакомство с Факерами","overview":"Описание фильма"}"#
        default:
            json = #"{"results":[]}"#
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
        Self.received.withLock { _ = $0.insert(url.path) }
    }
    override func stopLoading() {}
}
#endif
