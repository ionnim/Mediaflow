import Foundation

/// Jellyseerr's POST /request signals some failures inside the 2xx range: NoSeasonsAvailableError comes back as 202 + `{status, message}` when every selected season is already requested, processing, or available. Without dedicated handling those bodies die in the SeerrRequest decode as a generic "could not process server response".
enum SeerrRequestError: LocalizedError, Equatable {
    case movieNotReleased(Date?)
    case seasonNotStarted(firstEpisode: Date)
    case seasonReleaseUnconfirmed
    case noSeasonSelected
    case noSeasonsAvailable
    /// 201 whose body is a request object without a top-level `id`: Jellyseerr auto-approved, failed the Sonarr/Radarr handover (e.g. the series has no TVDB entry yet), and removed the just-created request before serializing it (TypeORM's remove() strips the id).
    case requestDiscarded
    case serverRejected(message: String)

    var errorDescription: String? {
        switch self {
        case .movieNotReleased(let date?):
            Self.upcomingMovieReleaseMessage(date)
        case .movieNotReleased(nil):
            String(
                localized: "catalog.request.release.unconfirmed",
                defaultValue: "Seerr has no confirmed digital or disc release for this movie. You can request it once a release is confirmed."
            )
        case .seasonNotStarted(let date):
            String(localized: "catalog.request.seasonRelease.upcoming \(date.formatted(date: .long, time: .omitted))")
        case .seasonReleaseUnconfirmed:
            String(localized: "catalog.request.seasonRelease.unconfirmed")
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

    private static func upcomingMovieReleaseMessage(_ date: Date) -> String {
        var format = Date.FormatStyle(date: .long, time: .omitted)
        format.timeZone = .gmt
        let day = date.formatted(format)
        return String(localized: "catalog.request.release.upcoming \(day)")
    }
}

extension SeerrSeasonRelease {
    var requestBlock: SeerrRequestError? {
        switch self {
        case .notStarted(let date): .seasonNotStarted(firstEpisode: date)
        case .unconfirmed: .seasonReleaseUnconfirmed
        case .airing, .complete: nil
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
        try await client.request(
            endpoint: SeerrEndpoint.myRequests(userID: userID, take: take, skip: skip, sort: sort),
            responseType: SeerrRequestsResult.self
        )
    }

    @MainActor
    func yearRecapRequestCount(
        userID: Int, from: Date, until: Date, sessionIsCurrent: @escaping @MainActor () -> Bool
    ) async throws -> Int? {
        guard userID > 0, from < until else { return nil }
        let pageSize = 100
        var seen = Set<Int>()
        var total: Int?
        var oldest: Date?
        var count = 0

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

            // A foreign author, missing date or overlapping page makes a precise count unavailable.
            for request in page.results {
                guard request.requestedBy?.id == userID, seen.insert(request.id).inserted,
                      let date = request.createdAt.flatMap(SeerrDate.parse),
                      oldest.map({ date <= $0 }) ?? true else { return nil }
                oldest = date
                if date >= from && date < until { count += 1 }
            }
            if seen.count == currentTotal || oldest.map({ $0 < from }) == true { return count }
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
