import Foundation

/// UserDataChanged is unsolicited on an authenticated session. It has no ordered
/// revision or save reason, so its payload can invalidate a read, never replace one.
nonisolated struct JellyfinUserDataMessage: Decodable, Sendable {
    let MessageType: String
    let MessageId: String?
    let Data: Payload?

    struct Payload: Decodable, Sendable {
        let UserId: String
        let UserDataList: [Entry]
        struct Entry: Decodable, Sendable { let ItemId: String? }
    }

    private enum CodingKeys: CodingKey { case MessageType, MessageId, Data }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        MessageType = try values.decode(String.self, forKey: .MessageType)
        MessageId = try values.decodeIfPresent(String.self, forKey: .MessageId)
        // ForceKeepAlive has an integer Data, other server messages have unrelated shapes.
        Data = MessageType == "UserDataChanged" ? try values.decode(Payload.self, forKey: .Data) : nil
    }

    static func decode(_ message: URLSessionWebSocketTask.Message) -> Self? {
        let bytes: Foundation.Data
        switch message {
        case .string(let text): bytes = Foundation.Data(text.utf8)
        case .data(let data): bytes = data
        @unknown default: return nil
        }
        return try? JSONDecoder().decode(Self.self, from: bytes)
    }

    static func normalized(_ id: String) -> String {
        id.replacingOccurrences(of: "-", with: "").lowercased()
    }

    struct Filter {
        let userID: String
        private var recent: [String] = []

        init(userID: String) { self.userID = normalized(userID) }

        mutating func changes(in message: JellyfinUserDataMessage) -> Set<String>? {
            guard let data = message.Data, !userID.isEmpty, normalized(data.UserId) == userID,
                  !data.UserDataList.isEmpty else { return nil }
            if let id = message.MessageId, !id.isEmpty {
                guard !recent.contains(id) else { return nil }
                if recent.count == 64 { recent.removeFirst() }
                recent.append(id)
            }
            return Set(data.UserDataList.compactMap { $0.ItemId.map(normalized) })
        }
    }
}

enum JellyfinUserDataSocket {
    enum Signal {
        case connected, fallback, changed(Set<String>)
    }

    /// Keep credentials out of the URL, including on installations under a base path.
    static func request(client: JellyfinClient) async throws -> URLRequest {
        let base = try await client.admittedBaseURL()
        try Task.checkCancellation()
        guard client.verifiedBaseURL == base, client.verifiedAccessToken?.isEmpty == false,
              var parts = URLComponents(url: base.appendingPathComponent("socket"), resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.host != nil else { throw APIError.invalidURL }
        switch parts.scheme?.lowercased() {
        case "https": parts.scheme = "wss"
        case "http": parts.scheme = "ws"
        default: throw APIError.invalidURL
        }
        parts.query = nil
        parts.fragment = nil
        guard let url = parts.url else { throw APIError.invalidURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue(client.verifiedAuthHeader, forHTTPHeaderField: "Authorization")
        return request
    }

    typealias Listener = @MainActor (URLRequest, @MainActor (JellyfinUserDataMessage) -> Bool) async -> Void

    /// Retry a failed upgrade independently of the bounded HTTP fallback. A quick
    /// open/close loop must not reset the backoff.
    static func follow(
        client: JellyfinClient, userID: String,
        current: @escaping @MainActor () -> Bool,
        connect: Listener = listen,
        signal: @escaping @MainActor (Signal) -> Void
    ) async {
        var filter = JellyfinUserDataMessage.Filter(userID: userID)
        var retry = 2
        var fallback: Task<Void, Never>?
        var lastCheck: ContinuousClock.Instant?
        defer { fallback?.cancel() }
        while !Task.isCancelled, current() {
            let start = ContinuousClock.now
            do {
                let request = try await request(client: client)
                guard !Task.isCancelled, current() else { return }
                var connected = false
                await connect(request) { message in
                    guard !Task.isCancelled, current() else { return false }
                    if !connected {
                        connected = true
                        fallback?.cancel()
                        fallback = nil
                        // A change can fall between even a very recent fallback
                        // read and the upgrade. The retry backoff bounds this read.
                        signal(.connected)
                        lastCheck = .now
                    }
                    if let ids = filter.changes(in: message) { signal(.changed(ids)) }
                    return true
                }
            } catch {
                // Transport errors can contain the endpoint. Recovery only needs the outcome.
            }
            guard !Task.isCancelled, current() else { return }
            if fallback == nil {
                fallback = Task {
                    while !Task.isCancelled, current() {
                        if lastCheck.map({ $0.duration(to: .now) >= .seconds(15) }) ?? true {
                            signal(.fallback)
                            lastCheck = .now
                        }
                        try? await Task.sleep(for: .seconds(15))
                    }
                }
            }
            if start.duration(to: .now) > .seconds(45) { retry = 2 }
            try? await Task.sleep(for: .seconds(retry))
            retry = min(30, retry * 2)
        }
    }

    fileprivate static func listen(
        _ request: URLRequest, received: @MainActor (JellyfinUserDataMessage) -> Bool
    ) async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: ServerTrustDelegate.shared, delegateQueue: nil)
        let socket = session.webSocketTask(with: request)
        socket.delegate = RedirectRefusalDelegate.shared
        socket.maximumMessageSize = 4 * 1024 * 1024
        defer {
            socket.cancel(with: .goingAway, reason: nil)
            session.finishTasksAndInvalidate()
        }
        await withTaskCancellationHandler {
            socket.resume()
            // Jellyfin 10.9–12.4 sends ForceKeepAlive on attach, expires idle clients
            // after 60s and answers each application-level KeepAlive. A protocol ping
            // alone would not reset the server's timer. Bound a silent proxy too.
            let heartbeat = Task {
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(25))
                        try await socket.send(.string(#"{"MessageType":"KeepAlive"}"#))
                    } catch {
                        if !Task.isCancelled { socket.cancel(with: .goingAway, reason: nil) }
                        return
                    }
                }
            }
            defer { heartbeat.cancel() }
            var deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while !Task.isCancelled {
                let remaining = ContinuousClock.now.duration(to: deadline)
                guard remaining > .zero,
                      let frame = await Deadline.race(remaining, { try? await socket.receive() }) ?? nil,
                      !Task.isCancelled else { return }
                guard let message = JellyfinUserDataMessage.decode(frame) else { continue }
                if message.MessageType == "KeepAlive" || message.MessageType == "ForceKeepAlive" {
                    deadline = .now.advanced(by: .seconds(40))
                    if message.MessageType == "ForceKeepAlive" {
                        do { try await socket.send(.string(#"{"MessageType":"KeepAlive"}"#)) }
                        catch { return }
                    }
                } else if message.Data == nil {
                    continue
                }
                guard received(message) else { return }
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }
}

/// A fixed window bounds latency under a burst. While HTTP is outstanding keep a
/// single trailing batch. Cancelling and restarting the request on every edge can
/// otherwise starve a slow server indefinitely.
@MainActor
final class UserDataRefreshQueue {
    typealias Read = @MainActor (Set<String>) async -> Bool
    private let read: Read
    private var worker: Task<Void, Never>?
    private var pending: Set<String>?
    private var stopped = false
    private var catchUp = false

    init(read: @escaping Read) { self.read = read }

    func submit(_ signal: JellyfinUserDataSocket.Signal) {
        guard !stopped else { return }
        if pending == nil { pending = [] }
        switch signal {
        case .changed(let ids) where !ids.isEmpty && ids.count <= 512:
            if !catchUp { pending?.formUnion(ids) }
            if (pending?.count ?? 0) > 512 { catchUp = true }
        default: catchUp = true
        }
        guard worker == nil else { return }
        worker = Task { [weak self] in await self?.drain() }
    }

    private func drain() async {
        defer { worker = nil }
        var retrying = false
        while !Task.isCancelled, pending != nil {
            try? await Task.sleep(for: retrying ? .seconds(2) : .milliseconds(250))
            guard !Task.isCancelled, let ids = pending else { return }
            let batch: Set<String> = catchUp ? [] : ids
            pending = nil
            catchUp = false
            let success = await read(batch)
            guard !Task.isCancelled else { return }
            if !success && (!retrying || pending != nil) {
                retrying = pending == nil
                pending = (pending ?? []).union(batch)
                if batch.isEmpty || (pending?.count ?? 0) > 512 { catchUp = true }
            } else {
                retrying = false
            }
        }
    }

    func stop() {
        stopped = true
        pending = nil
        worker?.cancel()
    }
}

/// A session can have more than one visible reader (e.g. two Mac windows).
/// Readers share the transport, but keep separate invalidation and HTTP work.
struct UserDataBinding: Equatable {
    let identity: ObjectIdentifier
    let serverID: String
    let userID: String
    let participants: UInt64
    let routes: UInt64
    let credentials: UInt64
    let route: ServerRoute?
    let routeGeneration: UInt64

    @MainActor init?(_ session: ServerSession, _ dependencies: DependencyContainer) {
        let registry = dependencies.sessionRegistry
        guard let id = session.server?.id, !session.userID.isEmpty,
              registry.resolve(serverID: id) === session else { return nil }
        identity = ObjectIdentifier(session)
        serverID = id
        userID = session.userID
        participants = registry.participantsRevision
        routes = registry.routesRevision
        credentials = dependencies.jellyfinCredentialGeneration
        route = dependencies.activeJellyfinRoute
        routeGeneration = dependencies.routeGeneration
    }
}

@MainActor
final class JellyfinUserDataFeed {
    typealias Signal = JellyfinUserDataSocket.Signal
    private var subscribers: [UUID: @MainActor (Signal) -> Void] = [:]
    private var transport: Task<Void, Never>?
    private var binding: UserDataBinding?
    private let connect: JellyfinUserDataSocket.Listener

    init(connect: @escaping JellyfinUserDataSocket.Listener = JellyfinUserDataSocket.listen) {
        self.connect = connect
    }

    func follow(_ key: UserDataBinding, session: ServerSession, dependencies: DependencyContainer,
                signal: @escaping @MainActor (Signal) -> Void) async {
        guard !Task.isCancelled, UserDataBinding(session, dependencies) == key else { return }
        if binding != key {
            transport?.cancel()
            subscribers.removeAll()
            binding = key
            transport = Task { [weak self, connect] in
                await JellyfinUserDataSocket.follow(client: session.client, userID: key.userID, current: {
                    self?.binding == key && UserDataBinding(session, dependencies) == key
                }, connect: connect) { event in
                    guard let self, self.binding == key else { return }
                    for notify in self.subscribers.values { notify(event) }
                }
            }
        } else {
            // The socket might have completed the handshake before this reader appeared.
            signal(.connected)
        }
        let id = UUID()
        subscribers[id] = signal
        defer {
            subscribers[id] = nil
            if subscribers.isEmpty {
                transport?.cancel()
                transport = nil
                binding = nil
            }
        }
        // SwiftUI cancels its task when the reader disappears or the binding changes.
        let (lifetime, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        for await _ in lifetime {}
    }
}
