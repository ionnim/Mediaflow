import Foundation

nonisolated struct SeerrQueueSnapshot: Decodable, Sendable {
    struct Quota: Decodable {
        struct Limit: Decodable {
            let limit: Int
            let remaining: Int?
            let days: Int?
            var used: Int? = nil
            var slots: Int? { limit == 0 ? Int.max : remaining }
        }
        let movie: Limit?
        let tv: Limit?
    }
    struct Entry: Decodable, Identifiable {
        struct Title: Decodable {
            let name: String
            let year: String?
            let posterPath: String?
        }
        let id: UUID
        let commandId: UUID
        let mediaType: SeerrMediaType
        let mediaId: Int
        let seasons: [Int]?
        let title: Title
        let state: String
        let reason: String?
        var locked: Bool { state == "sending" || state == "checking" }
        var attention: Bool { state == "attention" }
        var cost: Int { seasons?.count ?? 1 }
    }
    struct Event: Decodable {
        let id: UUID
        let commandId: UUID
        let name: String
        let mediaType: SeerrMediaType
        let mediaId: Int
        let seasons: [Int]?
        let reason: String
        let requestId: Int?
        let status: Int?
    }
    let binding: String
    let seerrUserId: Int
    let version: Int
    let sentVersion: Int
    let partialRequestsEnabled: Bool
    let quota: Quota?
    let entries: [Entry]
    let events: [Event]

    func rows(_ type: SeerrMediaType) -> [Entry] {
        let list = entries.filter { $0.mediaType == type }
        return list.filter { !$0.attention } + list.filter(\.attention)
    }

    func position(_ item: Entry) -> Int {
        (rows(item.mediaType).firstIndex { $0.id == item.id } ?? 0) + 1
    }

    var previews: [Entry] {
        let shows = rows(.tv), movies = rows(.movie)
        if let show = shows.first, let movie = movies.first { return [show, movie] }
        return Array((shows + movies).prefix(2))
    }

    func limit(_ type: SeerrMediaType) -> Quota.Limit? { type == .tv ? quota?.tv : quota?.movie }

    /// Reconcile the loaded history with Seerr's rolling quota before predicting any slot.
    /// The plugin splits partial requests into separate rows; whole seasons consume one slot each.
    @MainActor
    func submissionDates(_ type: SeerrMediaType, requests: [SeerrRequest], now: Date = .now) -> [UUID: Date] {
        guard let quota = limit(type), quota.limit > 0, let days = quota.days, days > 0,
              let used = quota.used, used >= 0, quota.remaining == max(0, quota.limit - used) else { return [:] }
        let calendar = Calendar(identifier: .gregorian)
        var expirations = [Date]()
        for request in requests where request.requestedBy?.id == seerrUserId && request.type == type
            && request.status != .declined && request.ignoreQuota != true {
            guard let raw = request.createdAt, let created = ISODateParser.parse(raw), created <= now,
                  let expires = calendar.date(byAdding: .day, value: days, to: created) else { return [:] }
            guard expires > now else { continue }
            let cost = type == .tv ? request.seasons?.count ?? 0 : 1
            guard cost > 0 else { return [:] }
            expirations.append(contentsOf: repeatElement(expires, count: cost))
        }
        guard expirations.count == used else { return [:] }
        expirations.sort()
        var result = [UUID: Date]()
        var cursor = 0
        var date = now
        for row in rows(type) where !row.attention {
            guard row.state == "waiting", row.reason == nil || row.reason == "quota",
                  row.cost > 0, row.cost <= quota.limit else { break }
            let needed = expirations.count - (quota.limit - row.cost)
            if needed > cursor {
                cursor = needed
                date = expirations[cursor - 1]
            }
            guard let next = calendar.date(byAdding: .day, value: days, to: date) else { break }
            if date > now { result[row.id] = date }
            expirations.append(contentsOf: repeatElement(next, count: row.cost))
        }
        return result
    }

    /// The destination is relative to the visible slice, even when additional rows are collapsed.
    static func movePosition(in rows: [Entry], source: UUID, before destination: UUID?) -> Int? {
        guard let from = rows.firstIndex(where: { $0.id == source }) else { return nil }
        let target: Int
        if let destination {
            guard let index = rows.firstIndex(where: { $0.id == destination }) else { return nil }
            target = index > from ? index - 1 : index
        } else {
            target = rows.count - 1
        }
        guard from != target, rows[min(from, target)...max(from, target)].allSatisfy({
            !$0.locked && !$0.attention && $0.mediaType == rows[from].mediaType
        }) else { return nil }
        return target + 1
    }

    func immediate(_ type: SeerrMediaType, count: Int, groups: [Int] = []) -> Int? {
        guard let slots = limit(type)?.slots else { return nil }
        let occupied = rows(type).filter { !$0.attention }.reduce(0) { $0 + $1.cost }
        let free = max(0, slots - occupied)
        if type == .tv && !partialRequestsEnabled {
            // Seerr requires a complete selection per series, not one indivisible batch across titles.
            var accepted = 0
            for size in groups.isEmpty ? [count] : groups {
                guard size <= free - accepted else { break }
                accepted += size
            }
            return accepted
        }
        return min(free, count)
    }
}

private nonisolated struct SeerrQueueCommand: Encodable, Sendable {
    let commandId: UUID
    let binding: String
    let version: Int
    let action: String
    let requests: [SeerrCreateRequestBody]?
    let itemId: UUID?
    let position: Int?
}

private nonisolated struct SeerrQueueEndpoint: APIEndpoint {
    let userID: Int
    let command: SeerrQueueCommand?
    var path: String { "/Mediaflow/v1/seerr/queue" }
    var queryItems: [URLQueryItem]? { [.init(name: "seerrUserId", value: String(userID))] }
    var method: HTTPMethod { command == nil ? .get : .post }
    var body: (any Encodable & Sendable)? { command }
    let bypassesResponseCache = true
    let followsRedirects = false
    var timeoutInterval: TimeInterval? { command == nil ? 20 : 100 }
}

@Observable @MainActor
final class SeerrRequestQueue {
    struct Scope: Equatable {
        let profile: ProfileKey
        let server: SeerrServer
        let account: Int
    }

    struct Pick: Identifiable {
        let id = UUID()
        let title: String
        let body: SeerrCreateRequestBody
        let posterPath: String?
        let year: String?
    }

    @ObservationIgnored private weak var dependencies: DependencyContainer?
    private var loaded: Scope?
    private var last: SeerrQueueSnapshot?
    private var direct = false
    private var issue: String?
    private var selection: [Pick] = []
    // Display labels are local to the current account and are never encoded in a queue command.
    private var submittedTitles: [SeerrMedia: String] = [:]
    var titles: [SeerrMedia: String] { loaded == scope ? submittedTitles : [:] }

    func name(for entry: SeerrQueueSnapshot.Entry) -> String {
        QueueText.name(entry.title.name, kind: entry.mediaType, id: entry.mediaId, titles: titles)
    }
    private var summary: String?
    private var pending: SeerrQueueCommand?
    private var mutation: UUID?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var readID = UUID()

    init(dependencies: DependencyContainer) { self.dependencies = dependencies }

    var scope: Scope? {
        guard let dependencies, let app = dependencies.appState, let profile = app.profileKey,
              let server = app.activeSeerrServer, let account = app.activeSeerrUser?.id,
              app.activeSeerrProfile == ProfileRef(serverID: profile.serverID, userID: profile.userID)
        else { return nil }
        return Scope(profile: profile, server: server, account: account)
    }

    // Keychain validation belongs at the session boundary, never in every poster or drag handle.
    func sessionIsCurrent() -> Bool {
        guard let scope else { return false }
        return dependencies?.myRequestsSeerrUserID == scope.account && loaded == scope
    }

    var snapshot: SeerrQueueSnapshot? { loaded == scope ? last : nil }
    var error: String? { loaded == scope ? issue : nil }
    var isDirect: Bool { loaded == scope && direct && scope != nil }
    var isWriting: Bool { mutation != nil && loaded == scope }
    var ready: Bool { (isDirect || snapshot != nil) && error == nil && !isWriting && !canRetry }
    var picks: [Pick] { loaded == scope && snapshot != nil ? selection : [] }
    var selectionSummary: String? { loaded == scope ? summary : nil }
    func dismissSummary() { summary = nil }

    var hasContent: Bool {
        snapshot?.entries.isEmpty == false || !picks.isEmpty || notice != nil || error != nil || selectionSummary != nil
    }
    private var dismissed: UUID?
    var notice: SeerrQueueSnapshot.Event? {
        guard let event = snapshot?.events.first(where: { $0.reason != "sent" && $0.reason != "existing" }),
              event.id != dismissed else { return nil }
        return event
    }
    func dismissNotice() { dismissed = notice?.id }

    func queued(_ kind: SeerrMediaType, _ id: Int) -> [SeerrQueueSnapshot.Entry] {
        snapshot?.rows(kind).filter { $0.mediaId == id } ?? []
    }

    func refresh() async {
        let current = scope
        if loaded != current {
            reading?.cancel()
            reading = nil
            readID = UUID()
            last = nil
            submittedTitles = [:]
            issue = nil
            direct = false
            pending = nil
            selection = []
            mutation = nil
            dismissed = nil
            summary = nil
            loaded = current
        }
        guard let current, mutation == nil, sessionIsCurrent() else { return }
        if let reading { await reading.value; return }
        let id = UUID()
        readID = id
        reading = Task { [weak self] in await self?.load(current, id: id) }
        await reading?.value
        if id == readID { reading = nil }
    }

    private func load(_ key: Scope, id: UUID) async {
        guard let dependencies else { return }
        let client = dependencies.jellyfinClient
        guard let token = client.accessToken else { issue = QueueText.reason("offline"); return }
        let current: () -> Bool = { [weak self] in
            self?.scope == key && self?.readID == id && client.accessToken == token && self?.sessionIsCurrent() == true
        }
        do {
            let features = try await client.mediaflowFeatures(viewerID: key.profile.userID, token: token, isCurrent: current)
            guard current() else { return }
            if features.contains("seerrRequestQueueV1") {
                let configured = try await client.request(endpoint: ManagedSeerrConfiguration.Endpoint(),
                    responseType: ManagedSeerrConfiguration.self, sessionIsCurrent: current)
                guard current() else { return }
                if let url = configured.url.flatMap(ManagedSeerrConfiguration.validatedURL),
                   [key.server.externalURL, key.server.internalURL].compactMap({ $0 }).contains(where: {
                       ManagedSeerrConfiguration.validatedURL($0.absoluteString) == url
                   }) {
                    guard let user = dependencies.appState?.activeSeerrUser,
                          ManagedSeerrConfiguration.matchesJellyfinUser(user, id: key.profile.userID) else {
                        throw QueueFailure("identity")
                    }
                    let data = try await client.request(endpoint: SeerrQueueEndpoint(userID: key.account, command: nil),
                        responseType: SeerrQueueSnapshot.self, sessionIsCurrent: current)
                    guard current() else { return }
                    try receive(data, key: key)
                    return
                }
            }
            // Only a successful capability/configuration check may select the legacy path.
            if pending != nil { throw QueueFailure("uncertain") }
            direct = true
            last = nil
            submittedTitles = [:]
            selection = []
            issue = nil
        } catch {
            if current() { issue = Self.message(error) }
        }
    }

    private func receive(_ data: SeerrQueueSnapshot, key: Scope) throws {
        guard data.seerrUserId == key.account, !data.binding.isEmpty else { throw QueueFailure("identity") }
        if let last, last.binding != data.binding {
            selection = []
            submittedTitles = [:]
            pending = nil
            dismissed = nil
            summary = nil
        }
        let previous = last
        let changed = previous?.binding == data.binding && data.sentVersion > (previous?.sentVersion ?? 0)
        direct = false
        last = data
        issue = nil
        if pending == nil, !submittedTitles.isEmpty {
            let visible = Set(data.entries.map { SeerrMedia.stub(tmdbID: $0.mediaId, mediaType: $0.mediaType) }
                + data.events.map { SeerrMedia.stub(tmdbID: $0.mediaId, mediaType: $0.mediaType) })
            submittedTitles = submittedTitles.filter { visible.contains($0.key) }
        }
        if let pending, mutation == nil {
            if data.entries.contains(where: { $0.commandId == pending.commandId }) ||
                data.events.contains(where: { $0.commandId == pending.commandId }) {
                self.pending = nil
                if pending.action == "add" {
                    selection = []
                    summary = QueueText.result(data, command: pending.commandId, titles: titles)
                }
            } else {
                issue = QueueText.reason("uncertain")
            }
        }
        if changed { NotificationCenter.default.post(name: .seerrRequestsDidChange, object: nil) }
    }

    func stage(_ body: SeerrCreateRequestBody, title: String, posterPath: String? = nil, year: String? = nil) {
        guard ready, snapshot != nil else { return }
        summary = nil
        selection.append(Pick(title: title, body: body, posterPath: posterPath, year: year))
    }

    func unstage(_ id: UUID) { selection.removeAll { $0.id == id } }

    func confirmSelection() async {
        guard !picks.isEmpty else { return }
        summary = try? await submit([])
    }

    func missingMovies(_ movies: [SeerrCollectionRequestPlan.Movie]) -> [SeerrCollectionRequestPlan.Movie] {
        let queued = snapshot?.rows(.movie).map(\.mediaId) ?? []
        let staged = picks.filter { $0.body.mediaType == .movie }.map { $0.body.mediaId }
        var seen = Set(queued + staged)
        return movies.filter { seen.insert($0.id).inserted }
    }

    func submit(_ requests: [SeerrCreateRequestBody], titleFor: (SeerrCreateRequestBody) -> String? = { _ in nil }) async throws -> String? {
        guard let last = snapshot, ready else { throw QueueFailure("offline") }
        let all = selection.map(\.body) + requests
        guard !all.isEmpty else { throw QueueFailure("invalid") }
        for pick in selection {
            submittedTitles[.stub(tmdbID: pick.body.mediaId, mediaType: pick.body.mediaType)] = pick.title
        }
        for body in requests {
            if let title = titleFor(body) {
                submittedTitles[.stub(tmdbID: body.mediaId, mediaType: body.mediaType)] = title
            }
        }
        let cmd = SeerrQueueCommand(commandId: UUID(), binding: last.binding, version: last.version,
            action: "add", requests: all, itemId: nil, position: nil)
        let result = try await write(cmd)
        selection = []
        return QueueText.result(result, command: cmd.commandId, titles: titles)
    }

    func edit(_ entry: SeerrQueueSnapshot.Entry, position: Int?) async {
        guard let current = snapshot, ready, !entry.locked else { return }
        let cmd = SeerrQueueCommand(commandId: UUID(), binding: current.binding, version: current.version,
            action: position == nil ? "remove" : "move", requests: nil, itemId: entry.id, position: position)
        _ = try? await write(cmd)
    }

    var canRetry: Bool { loaded == scope && pending != nil }

    func retry() async {
        guard let cmd = pending, loaded == scope else { await refresh(); return }
        if let result = try? await write(cmd), cmd.action == "add" {
            selection = []
            summary = QueueText.result(result, command: cmd.commandId, titles: titles)
        }
    }

    private func write(_ cmd: SeerrQueueCommand) async throws -> SeerrQueueSnapshot {
        guard let key = scope, loaded == key, let client = dependencies?.jellyfinClient,
              let token = client.accessToken, mutation == nil, sessionIsCurrent() else { throw CancellationError() }
        readID = UUID()
        reading = nil
        mutation = cmd.commandId
        pending = cmd
        let live: () -> Bool = { [weak self] in
            self?.scope == key && self?.mutation == cmd.commandId && token == client.accessToken && self?.sessionIsCurrent() == true
        }
        defer { if mutation == cmd.commandId { mutation = nil } }
        do {
            let data = try await client.request(endpoint: SeerrQueueEndpoint(userID: key.account, command: cmd),
                responseType: SeerrQueueSnapshot.self, sessionIsCurrent: live)
            guard live() else { throw CancellationError() }
            try receive(data, key: key)
            pending = nil
            return data
        } catch {
            guard live() else { throw CancellationError() }
            let message = Self.message(error, kind: cmd.requests?.count == 1 ? cmd.requests?.first?.mediaType : nil)
            if case APIError.httpError(let code, _) = error, [400, 403, 409, 422].contains(code) {
                pending = nil
                if code == 409 {
                    mutation = nil
                    await refresh()
                    guard scope == key else { throw CancellationError() }
                }
            }
            issue = message
            throw QueueFailure(message: message)
        }
    }

    private static func message(_ error: Error, kind: SeerrMediaType? = nil) -> String {
        if let failure = error as? QueueFailure { return failure.message }
        if case APIError.httpError(let code, let data) = error {
            if code == 409 { return QueueText.reason("changed") }
            if let data, let json = try? JSONDecoder().decode([String: String].self, from: data),
               let reason = json["reason"] { return QueueText.reason(reason, kind: kind) }
            if code == 403 { return QueueText.reason("identity") }
        }
        return QueueText.reason("offline")
    }
}

struct QueueFailure: LocalizedError {
    let message: String
    nonisolated var errorDescription: String? { message }
    init(_ reason: String) { message = QueueText.reason(reason) }
    init(message: String) { self.message = message }
}
