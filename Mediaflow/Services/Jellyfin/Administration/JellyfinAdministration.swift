import Foundation
import Observation

/// An administrative capability for exactly one live credential. The route and
/// header come from JellyfinClient after admission, never from a saved admin key.
@MainActor @Observable
final class JellyfinAdministration {
    private let serverID: String
    private let userID: String
    private let isCurrent: () -> Bool
    private let admit: () async throws -> (URL, String)
    private let session: URLSession
    private(set) var revoked = false
    private(set) var writing = false
    private(set) var serverName: String
    private(set) var version: String
    private(set) var webBase: URL?
    private(set) var pending: AdminResource?
    private var reconcile: ((AdminJSON) throws -> Bool)?
    private var exports: Set<URL> = []

    init(serverID: String, userID: String, name: String, version: String, session: URLSession,
         isCurrent: @escaping () -> Bool, admit: @escaping () async throws -> (URL, String)) {
        self.serverID = serverID
        self.userID = userID
        serverName = name
        self.version = version
        self.session = session
        self.isCurrent = isCurrent
        self.admit = admit
    }

    var active: Bool { !revoked && isCurrent() }
    var serverLabel: String { "\(serverName) · \(serverID.prefix(8))" }

    func revoke() {
        revoked = true
        reconcile = nil
        pending = nil
        webBase = nil
        session.invalidateAndCancel()
        for url in exports { removeExport(url) }
    }

    private func check() throws {
        guard active else { revoke(); throw AdminFailure.denied }
        try Task.checkCancellation()
    }

    private func makeRequest(_ endpoint: AdminRequest) async throws -> URLRequest {
        try check()
        let (base, auth) = try await admit()
        try check()
        guard !auth.isEmpty, base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
              ["http", "https"].contains(base.scheme?.lowercased() ?? ""),
              !endpoint.path.split(separator: "/").contains(".."),
              var url = URLComponents(url: base.appendingPathComponent(endpoint.path), resolvingAgainstBaseURL: false)
        else { throw AdminFailure.invalid }
        if !endpoint.query.isEmpty {
            url.queryItems = endpoint.query.map { URLQueryItem(name: $0.key, value: $0.value) }
            url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let target = url.url else { throw AdminFailure.invalid }
        var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: endpoint.path == "Backup/Create" ? 3600 : 60)
        request.httpMethod = endpoint.method
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let body = endpoint.body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        webBase = base
        return request
    }

    private func validate(_ response: URLResponse) throws {
        try check()
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw AdminFailure.connection }
        switch status {
        case 200...299: return
        case 401, 403: revoke(); throw AdminFailure.denied
        case 404, 405, 501: throw AdminFailure.unavailable
        case 507: throw AdminFailure.storage
        default: throw AdminFailure.rejected(status)
        }
    }

    private func send(_ request: URLRequest) async throws -> AdminJSON {
        let (data, response) = try await session.data(for: request)
        try validate(response)
        guard !data.isEmpty else { return .null }
        return try await Self.decode(data)
    }

    @concurrent nonisolated private static func decode(_ data: Data) async throws -> AdminJSON {
        try JSONDecoder().decode(AdminJSON.self, from: data)
    }

    func verify() async throws {
        let user = try await send(makeRequest(.init(path: "Users/Me")))
        try check()
        func matches(_ a: String, _ b: String) -> Bool {
            !a.isEmpty && a.replacingOccurrences(of: "-", with: "").lowercased()
                == b.replacingOccurrences(of: "-", with: "").lowercased()
        }
        guard matches(user.id, userID), matches(user["ServerId"].string, serverID),
              user["Policy"]["IsAdministrator"].bool else {
            revoke()
            throw AdminFailure.denied
        }
    }

    func identify() async throws {
        let info = try await read(.init(path: "System/Info"))
        if !info["ServerName"].string.isEmpty { serverName = info["ServerName"].string }
        version = info["Version"].string
    }

    func read(_ endpoint: AdminRequest) async throws -> AdminJSON {
        guard endpoint.method == "GET" || endpoint.path == "Environment/ValidatePath" else { throw AdminFailure.invalid }
        try await verify()
        let value = try await send(makeRequest(endpoint))
        try check()
        return value
    }

    func load(_ resource: AdminResource) async throws -> AdminJSON {
        let value = try await resource.validated(read(resource.request))
        if resource == .configuration, !value["ServerName"].string.isEmpty {
            serverName = value["ServerName"].string
        }
        if pending == resource, try reconcile?(value) == true {
            pending = nil
            reconcile = nil
        }
        return value
    }

    /// Keep a lost acknowledgement distinct from a definite rejection. A second
    /// mutation cannot run while the previous outcome is still being determined.
    func apply(_ action: AdminAction) async throws -> AdminJSON {
        guard !writing, pending == nil else { throw AdminFailure.busy }
        writing = true
        defer { writing = false }
        let current = try await load(action.resource)
        let change = try await action.prepare(current, self)
        try await verify()
        let request = try await makeRequest(change.request)
        pending = action.resource
        var acknowledgement: AdminJSON?
        reconcile = { [weak self] value in
            // Once the target has changed, never accept or wait for a different operation's result.
            if change.superseded(value) {
                self?.pending = nil
                self?.reconcile = nil
                throw AdminFailure.conflict
            }
            return change.observed(value, acknowledgement)
        }
        func readBack() async throws -> AdminJSON? {
            do { return try await load(action.resource) }
            catch AdminFailure.conflict where pending == nil { throw AdminFailure.conflict }
            catch { return nil }
        }
        let response: AdminJSON
        do {
            response = try await send(request)
        } catch {
            try check()
            if let failure = error as? AdminFailure {
                switch failure {
                case .unavailable, .storage, .rejected(400), .rejected(409), .rejected(422):
                    pending = nil
                    reconcile = nil
                    throw failure
                default: break
                }
            }
            // Never replay even an apparently timed-out DELETE or a long backup.
            let latest = try await readBack()
            try check()
            guard let latest, pending == nil else { throw AdminFailure.uncertain }
            return latest
        }
        if change.restartsServer {
            // HTTP 204 acknowledges scheduling. Only a new session can assess the restored server.
            revoke()
            return .null
        }
        acknowledgement = response
        for delay in [0, 400, 1200] {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            if let latest = try await readBack(), pending == nil { return latest }
            try check()
        }
        throw AdminFailure.uncertain
    }

    func manifest(for archive: AdminJSON) async throws -> AdminJSON {
        let path = archive["Path"].string
        guard path.lowercased().hasSuffix(".zip") else { throw AdminFailure.archive }
        let result = try await read(.init(path: "Backup/Manifest", query: ["path": path]))
        guard result == archive, !result["DateCreated"].string.isEmpty,
              result["Options"]["Database"].bool else { throw AdminFailure.archive }
        return result
    }

    func supportsRestore(_ manifest: AdminJSON) -> Bool {
        func parts(_ value: String) -> [Int]? {
            let fields = value.split(separator: ".")
            let numbers = fields.compactMap { Int($0) }
            guard (3...4).contains(fields.count), numbers.count == fields.count,
                  numbers.allSatisfy({ $0 >= 0 }) else { return nil }
            return numbers + Array(repeating: 0, count: 4 - fields.count)
        }
        guard let host = parts(version), let source = parts(manifest["ServerVersion"].string) else { return false }
        return manifest["BackupEngineVersion"].string == "0.2.0" && !host.lexicographicallyPrecedes(source)
    }

    func preview(log: String) async throws -> (String, Bool) {
        try await verify()
        let request = try await makeRequest(.init(path: "System/Logs/Log", query: ["name": log]))
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        try validate(response)
        let limit = 192 * 1024
        var buffer = [UInt8]()
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count > limit { break }
        }
        try check()
        return (String(decoding: buffer.prefix(limit), as: UTF8.self), buffer.count > limit)
    }

    func export(log: String) async throws -> URL {
        try await verify()
        let request = try await makeRequest(.init(path: "System/Logs/Log", query: ["name": log]))
        let (temp, response) = try await session.download(for: request)
        try validate(response)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Jellyfin-\(UUID()).log")
        try FileManager.default.moveItem(at: temp, to: file)
        exports.insert(file)
        return file
    }

    func removeExport(_ url: URL) {
        guard exports.remove(url) != nil else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
