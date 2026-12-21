import Foundation

/// Jellyfin replaces whole configuration objects. Retain nulls, nested extension
/// fields and full-width Int64 ticks, including data introduced by newer servers.
nonisolated enum AdminJSON: Codable, Equatable, Sendable {
    case object([String: AdminJSON]), array([AdminJSON]), text(String), number(Decimal), flag(Bool), null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .flag(b) }
        else if let s = try? c.decode(String.self) { self = .text(s) }
        else if let n = try? c.decode(Decimal.self) { self = .number(n) }
        else if let a = try? c.decode([Self].self) { self = .array(a) }
        else { self = .object(try c.decode([String: Self].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .flag(let b): try c.encode(b)
        case .text(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .array(let a): try c.encode(a)
        case .object(let d): try c.encode(d)
        }
    }

    var fields: [String: Self] { if case let .object(d) = self { d } else { [:] } }
    var rows: [Self] { if case let .array(a) = self { a } else { [] } }
    var string: String {
        switch self {
        case .text(let s): s
        case .number(let n): NSDecimalNumber(decimal: n).stringValue
        default: ""
        }
    }
    var bool: Bool { self == .flag(true) }
    var int: Int { Int(string) ?? 0 }
    var id: String { self["Id"].string }
    var name: String { self["Name"].string }
    subscript(key: String) -> Self {
        get { fields[key] ?? .null }
        set {
            var copy = fields
            copy[key] = newValue
            self = .object(copy)
        }
    }

    /// Three-way comparison. Arrays are atomic because indices can move in the web client.
    func merging(_ draft: Self, over current: Self) throws -> Self {
        if self == draft { return current }
        if case .object = self, case .object = draft, case .object = current {
            var result = current.fields
            for key in Set(fields.keys).union(draft.fields.keys) where fields[key] != draft.fields[key] {
                guard let proposed = draft.fields[key] else { throw AdminFailure.conflict }
                if let before = fields[key], let now = current.fields[key] {
                    result[key] = try before.merging(proposed, over: now)
                } else {
                    guard fields[key] == current.fields[key] || current.fields[key] == proposed else {
                        throw AdminFailure.conflict
                    }
                    result[key] = proposed
                }
            }
            return .object(result)
        }
        guard self == current || draft == current else { throw AdminFailure.conflict }
        return draft
    }

    func includesChanges(from original: Self, to draft: Self) -> Bool {
        (try? original.merging(draft, over: self)) == self
    }
}

nonisolated enum AdminFailure: Error, Equatable {
    case denied, invalid, conflict, unavailable, connection, rejected(Int), uncertain, busy, storage, archive
}

nonisolated struct AdminRequest {
    let path: String
    var method = "GET"
    var query: [String: String] = [:]
    var body: AdminJSON?
}

nonisolated enum AdminResource: Hashable {
    case configuration, encoding, liveTV, dateAdded, nfo, libraries, keys, backups, logs, tasks, mapping(String)

    var request: AdminRequest {
        switch self {
        case .configuration: .init(path: "System/Configuration")
        case .encoding: .init(path: "System/Configuration/encoding")
        case .liveTV: .init(path: "System/Configuration/livetv")
        case .dateAdded: .init(path: "System/Configuration/metadata")
        case .nfo: .init(path: "System/Configuration/xbmcmetadata")
        case .libraries: .init(path: "Library/VirtualFolders")
        case .keys: .init(path: "Auth/Keys")
        case .backups: .init(path: "Backup")
        case .logs: .init(path: "System/Logs")
        case .tasks: .init(path: "ScheduledTasks", query: ["isHidden": "false"])
        case .mapping(let id): .init(path: "LiveTv/ChannelMappingOptions", query: ["providerId": id])
        }
    }

    func validated(_ response: AdminJSON) throws -> AdminJSON {
        switch self {
        case .configuration, .encoding, .liveTV, .dateAdded, .nfo, .mapping:
            guard !response.fields.isEmpty else { throw AdminFailure.invalid }
        case .keys:
            guard case .array = response["Items"] else { throw AdminFailure.invalid }
            return response["Items"]
        default:
            guard case .array = response else { throw AdminFailure.invalid }
        }
        return response
    }
}
