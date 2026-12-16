import Testing
import Foundation
@testable import Mediaflow

/// The request draft is what the request sheet edits and submits, pulled out of CatalogDetailView so
/// the rules (what may be submitted, what goes in the payload, what gets preselected) are checkable
/// without a view (upstream #132).
@MainActor
struct SeerrRequestDraftTests {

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
        #expect(draft.seasonsPayload == nil)
    }

    @Test(arguments: [nil, Date.distantFuture])
    func aMovieWithoutAnArrivedReleaseNeverPosts(_ date: Date?) async {
        let draft = SeerrRequestDraft(mediaType: .movie, tmdbID: 42, movieReleaseDate: date)
        let spy = CreateSpy()

        #expect(!draft.canSubmit)
        #expect(draft.movieReleaseBlock == .movieNotReleased(date))
        #expect(await draft.submit(service: spy) == false)
        #expect(draft.error != nil)
        await #expect(throws: SeerrRequestError.movieNotReleased(date)) {
            try await draft.send(using: spy)
        }
        #expect(spy.calls.isEmpty)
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

    @Test func onlySeasonsWithAiredEpisodesAreSelectedAndPosted() async throws {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42)
        let spy = CreateSpy()
        let releases: [Int: SeerrSeasonRelease] = [
            1: .complete, 2: .airing(finale: .distantFuture),
            3: .notStarted(firstEpisode: .distantFuture), 4: .unconfirmed
        ]
        draft.prepareSeasons((1...4).map { season($0) }, preferredSeason: 3)
        #expect(!draft.canSubmit)
        draft.applySeasonReleases(releases, status: { _ in nil })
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
        #expect(spy.calls.map(\.seasons) == [[1, 2]])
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
    }

    @Test(arguments: [false, true])
    func nonAdminsSendTheirPreselectedTagAndNoFolder(_ managesRequests: Bool) async throws {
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
        draft.options.rootFolder = "/tv-4k"
        prepareReleasedSeasons([1], in: draft)
        draft.toggle(1)

        #expect(!draft.options.canChooseRootFolder)
        #expect(draft.options.tagIDs == [1, 14])
        let spy = CreateSpy()
        #expect(await draft.submit(service: spy))
        let call = try #require(spy.calls.first)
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

        #expect(draft.options.canChooseRootFolder)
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
        #expect(options.canChooseRootFolder)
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

    @Test func onlyWhatTheUserChangedIsSent() async {
        let draft = SeerrRequestDraft(mediaType: .tv, tmdbID: 42, options: await resolvedOptions(defaultConfig()))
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
    @Test func aValidatedFallbackIsStillSent() async {
        let config = defaultConfig()
        config.servers = [SeerrServiceServer(
            id: 3, name: "Sonarr", isDefault: true, is4k: false,
            activeProfileId: 999, activeDirectory: "/tv", activeLanguageProfileId: 9
        )]
        config.sonarrDetailsToReturn = details(activeProfileID: 999)
        let options = await resolvedOptions(config)
        #expect(options.profileIDPayload == 7)
        #expect(options.rootFolderPayload == nil)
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
