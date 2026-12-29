import Foundation

/// Jellyseerr's POST /request signals some failures inside the 2xx range: NoSeasonsAvailableError comes back as 202 + `{status, message}` when every selected season is already requested, processing, or available. Without dedicated handling those bodies die in the SeerrRequest decode as a generic "could not process server response".
enum SeerrRequestError: LocalizedError, Equatable {
    case noSeasonSelected
    case noSeasonsAvailable
    /// 201 whose body is a request object without a top-level `id`: Jellyseerr auto-approved, failed the Sonarr/Radarr handover (e.g. the series has no TVDB entry yet), and removed the just-created request before serializing it (TypeORM's remove() strips the id).
    case requestDiscarded
    case serverRejected(message: String)

    var errorDescription: String? {
        switch self {
        case .noSeasonSelected:
            String(localized: "catalog.request.seasonRelease.selectSeason")
        case .noSeasonsAvailable:
            String(
                localized: "error.seerr.noSeasonsAvailable",
                defaultValue: "All selected seasons have already been requested or are already available"
            )
        case .requestDiscarded:
            String(
                localized: "error.seerr.requestDiscarded",
                defaultValue: "The server discarded the request because it could not be handed over to Sonarr/Radarr. Very new titles are often not requestable yet."
            )
        case .serverRejected(let message):
            message
        }
    }
}

private nonisolated struct SeerrErrorBody: Decodable {
    let message: String?
}

private nonisolated struct SeerrDiscardedRequestProbe: Decodable {
    struct AnyObjectStub: Decodable {}
    let id: Int?
    let type: SeerrMediaType?
    let media: AnyObjectStub?
}

protocol SeerrRequestServiceProtocol: Sendable {
    func createRequest(
        mediaType: SeerrMediaType,
        tmdbID: Int,
        seasons: [Int]?,
        serverID: Int?,
        profileID: Int?,
        rootFolder: String?,
        languageProfileID: Int?,
        tags: [Int]?
    ) async throws -> SeerrRequest

    func myRequests(userID: Int, take: Int, skip: Int, sort: SeerrRequestSort) async throws -> SeerrRequestsResult

    /// Admin queue (all users, status-filtered); needs MANAGE_REQUESTS/ADMIN in `SeerrUser.permissions`. A revoked permission surfaces 403 as `APIError.unauthorized`.
    func allRequests(
        filter: SeerrRequestFilter,
        take: Int,
        skip: Int
    ) async throws -> SeerrRequestsResult

    @discardableResult
    func approveRequest(requestID: Int) async throws -> SeerrRequest

    @discardableResult
    func declineRequest(requestID: Int) async throws -> SeerrRequest

    @discardableResult
    func retryRequest(requestID: Int) async throws -> SeerrRequest

    func deleteRequest(requestID: Int) async throws

    @discardableResult
    func updateRequest(
        requestID: Int,
        body: SeerrRequestUpdateBody
    ) async throws -> SeerrRequest
}

@MainActor
final class SeerrRequestService: SeerrRequestServiceProtocol {
    private let client: SeerrClient

    init(client: SeerrClient) {
        self.client = client
    }

    func createRequest(
        mediaType: SeerrMediaType,
        tmdbID: Int,
        seasons: [Int]? = nil,
        serverID: Int? = nil,
        profileID: Int? = nil,
        rootFolder: String? = nil,
        languageProfileID: Int? = nil,
        tags: [Int]? = nil
    ) async throws -> SeerrRequest {
        let body = SeerrCreateRequestBody(
            mediaType: mediaType,
            mediaId: tmdbID,
            seasons: seasons,
            serverId: serverID,
            profileId: profileID,
            rootFolder: rootFolder,
            languageProfileId: languageProfileID,
            tags: tags
        )
        let (data, response) = try await client.requestData(
            endpoint: SeerrEndpoint.createRequest(body: body)
        )
        if response.statusCode == 202 {
            throw SeerrRequestError.noSeasonsAvailable
        }
        do {
            return try await client.decode(SeerrRequest.self, from: data)
        } catch {
            // Field-debuggable via the Support log: a 2xx that is neither a request object nor a {message} error body is otherwise invisible.
            LogTap.shared.note(
                "[seerr] createRequest undecodable: HTTP \(response.statusCode), \(data.count) bytes, error: \(error)"
            )
            LogTap.shared.note(
                "[seerr] createRequest body: \(String(decoding: data.prefix(4096), as: UTF8.self))"
            )
            // Unknown 2xx error variant: show the server's own message over a generic decode failure.
            if let message = (try? await client.decode(SeerrErrorBody.self, from: data))?.message {
                throw SeerrRequestError.serverRejected(message: message)
            }
            if let probe = try? await client.decode(SeerrDiscardedRequestProbe.self, from: data),
               probe.id == nil, probe.type != nil, probe.media != nil {
                throw SeerrRequestError.requestDiscarded
            }
            throw error
        }
    }

    func myRequests(userID: Int, take: Int = 50, skip: Int = 0, sort: SeerrRequestSort = .added) async throws -> SeerrRequestsResult {
        try await myRequests(userID: userID, take: take, skip: skip, sort: sort, fresh: false)
    }

    func myRequests(userID: Int, take: Int, skip: Int, sort: SeerrRequestSort, fresh: Bool) async throws -> SeerrRequestsResult {
        try await client.request(
            endpoint: SeerrEndpoint.myRequests(userID: userID, take: take, skip: skip, sort: sort, fresh: fresh),
            responseType: SeerrRequestsResult.self
        )
    }

    nonisolated struct RecapSummary: Sendable {
        var count = 0
        var available = 0
        var known = true
        var matches: [YearRecapMatch] = []
        fileprivate var head: [Head] = []
    }

    private struct RecapKey: Equatable {
        let profile: ProfileKey?
        let server: String?
        let generation: UInt64
        let author: Int
        let from: Date
        let until: Date
    }

    fileprivate nonisolated struct Head: Equatable, Sendable {
        let id: Int
        let author: Int?
        let updated: String?
        let status: Int
        let media: Int?
        init(_ value: SeerrRequest) {
            id = value.id
            author = value.requestedBy?.id
            updated = value.updatedAt
            status = value.status.rawValue
            media = value.media?.status?.rawValue
        }
    }

    private var recapRevision = 0
    private var recapCache: (key: RecapKey, total: Int, head: [Head], summary: RecapSummary, expires: ContinuousClock.Instant)?

    func invalidateYearRecap() {
        recapRevision &+= 1
        recapCache = nil
    }

    func yearRecapRequestCount(
        userID: Int, from: Date, until: Date, sessionIsCurrent: @escaping @MainActor () -> Bool
    ) async throws -> Int? {
        try await yearRecapSummary(userID: userID, from: from, until: until, sessionIsCurrent: sessionIsCurrent)?.count
    }

    @MainActor
    func yearRecapSummary(
        userID: Int, from: Date, until: Date, profile: ProfileKey? = nil, sessionIsCurrent: @escaping @MainActor () -> Bool
    ) async throws -> RecapSummary? {
        guard userID > 0, from < until else { return nil }
        let pageSize = 100
        var seen = Set<Int>()
        var total: Int?
        var oldest: Date?
        let revision = recapRevision
        let key = RecapKey(profile: profile, server: client.serverID, generation: client.sessionGeneration,
                           author: userID, from: from, until: until)
        var summary = RecapSummary()

        // Pages are ordered by creation time. Bound the work for accounts with a large archive.
        for _ in 0..<12 {
            try Task.checkCancellation()
            guard sessionIsCurrent() else { throw CancellationError() }
            let page = try await client.request(
                endpoint: SeerrEndpoint.myRequests(userID: userID, take: pageSize, skip: seen.count, sort: .added, fresh: true),
                responseType: SeerrRequestsResult.self,
                sessionIsCurrent: sessionIsCurrent
            )
            let currentTotal = page.pageInfo.results
            guard total == nil || total == currentTotal,
                  page.results.count <= pageSize, seen.count + page.results.count <= currentTotal else { return nil }
            total = currentTotal

            guard revision == recapRevision, sessionIsCurrent() else { throw CancellationError() }
            // Revalidate access and the newest page even on a hit. Never keep the raw list.
            if seen.isEmpty, let cache = recapCache, cache.key == key, cache.total == currentTotal,
               cache.head == page.results.map({ Head($0) }), cache.expires > .now { return cache.summary }
            if seen.isEmpty { summary.head = page.results.map { Head($0) } }

            // A foreign author, missing date or overlapping page makes a precise count unavailable.
            for request in page.results {
                guard request.requestedBy?.id == userID, seen.insert(request.id).inserted,
                      let date = request.createdAt.flatMap(SeerrDate.parse),
                      oldest.map({ date <= $0 }) ?? true else { return nil }
                oldest = date
                if date >= from && date < until {
                    summary.count += 1
                    let ready = request.status == .completed ||
                        (request.is4k != true && request.media?.status == .available)
                    if ready { summary.available += 1 }
                    if request.status != .completed && (request.is4k == true || request.media?.status == nil) { summary.known = false }
                    let seasons = request.type == .tv ? (request.seasons ?? []).map(\.seasonNumber) : []
                    guard let id = request.media?.tmdbId, id > 0, request.media?.mediaType.map({ $0 == request.type }) ?? true,
                          request.type == .movie || (request.type == .tv && !seasons.isEmpty && seasons.count <= 256) else { continue }
                    summary.matches.append(.init(tmdbId: id, type: request.type.rawValue, seasons: seasons,
                                                 createdUtcMs: Int64((date.timeIntervalSince1970 * 1000).rounded())))
                }
            }
            if seen.count == currentTotal || oldest.map({ $0 < from }) == true {
                recapCache = (key, currentTotal, summary.head, summary, .now + .seconds(45))
                return summary
            }
            guard !page.results.isEmpty else { return nil }
        }
        return nil
    }

    func allRequests(
        filter: SeerrRequestFilter,
        take: Int = 50,
        skip: Int = 0
    ) async throws -> SeerrRequestsResult {
        try await client.request(
            endpoint: SeerrEndpoint.allRequests(filter: filter, take: take, skip: skip),
            responseType: SeerrRequestsResult.self
        )
    }

    @discardableResult
    func approveRequest(requestID: Int) async throws -> SeerrRequest {
        try await client.request(
            endpoint: SeerrEndpoint.approveRequest(requestID: requestID),
            responseType: SeerrRequest.self
        )
    }

    @discardableResult
    func declineRequest(requestID: Int) async throws -> SeerrRequest {
        try await client.request(
            endpoint: SeerrEndpoint.declineRequest(requestID: requestID),
            responseType: SeerrRequest.self
        )
    }

    @discardableResult
    func retryRequest(requestID: Int) async throws -> SeerrRequest {
        try await client.request(
            endpoint: SeerrEndpoint.retryRequest(requestID: requestID),
            responseType: SeerrRequest.self
        )
    }

    func deleteRequest(requestID: Int) async throws {
        try await client.request(
            endpoint: SeerrEndpoint.deleteRequest(requestID: requestID)
        )
    }

    @discardableResult
    func updateRequest(
        requestID: Int,
        body: SeerrRequestUpdateBody
    ) async throws -> SeerrRequest {
        try await client.request(
            endpoint: SeerrEndpoint.updateRequest(requestID: requestID, body: body),
            responseType: SeerrRequest.self
        )
    }
}
