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
    #if !os(tvOS)
    case optimizer, optimizerHistory
    case optimizerFolders(parent: OptimizerFolder, offset: Int)
    case optimizerFindings(offset: Int, dismissed: Bool, inventory: Bool = false)
    case optimizerFinding(id: String, inventory: Bool = false)
    static let optimizerBase = "MediaflowOptimizer/v1/"
    static let optimizerPageSize = 50
    #endif

    var request: AdminRequest {
        switch self {
        case .configuration: .init(path: "System/Configuration")
        case .encoding: .init(path: "System/Configuration/encoding")
        case .liveTV: .init(path: "System/Configuration/livetv")
        case .dateAdded: .init(path: "System/Configuration/metadata")
        case .nfo: .init(path: "System/Configuration/xbmcmetadata")
        case .libraries: .init(path: "Library/VirtualFolders")
        #if !os(tvOS)
        case .optimizer: .init(path: Self.optimizerBase + "status")
        case .optimizerHistory: .init(path: Self.optimizerBase + "history")
        case let .optimizerFolders(parent, offset):
            .init(path: Self.optimizerBase + "folders", query: [
                "libraryId": parent.library, "rootId": parent.root, "relative": parent.relative,
                "offset": String(offset), "limit": String(Self.optimizerPageSize)
            ])
        case let .optimizerFindings(offset, dismissed, inventory):
            .init(path: Self.optimizerBase + "findings", query: [
                "offset": String(offset), "limit": String(Self.optimizerPageSize),
                "dismissed": String(dismissed), "inventory": String(inventory)
            ])
        case let .optimizerFinding(id, inventory):
            .init(path: Self.optimizerBase + "findings", query: ["id": id, "inventory": String(inventory)])
        #endif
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
        #if !os(tvOS)
        case .optimizer:
            guard response["apiVersion"] == .number(1), response["readOnly"].bool,
                  case .flag = response["running"], case .text = response["runId"],
                  case .array(let libraries) = response["libraries"], case .array = response["keepLanguages"],
                  Set(libraries.map(\.optimizerID)).count == libraries.count,
                  libraries.allSatisfy({ !$0.optimizerID.isEmpty && [.flag(true), .flag(false)].contains($0["enabled"]) })
            else { throw AdminFailure.invalid }
            if response.optimizerExtended {
                guard response.optimizerRangeValid, case .array(let folders) = response["folders"],
                      folders.count <= OptimizerFolder.maxCount, response.optimizerFolders.count == folders.count,
                      libraries.allSatisfy({ library in
                          guard case .array(let roots) = library["roots"] else { return false }
                          return roots.allSatisfy { $0.hasFindingID && !$0["name"].string.isEmpty }
                              && Set(roots.map(\.optimizerID)).count == roots.count
                      }) else { throw AdminFailure.invalid }
            }
        case let .optimizerFolders(parent, _):
            guard case .array(let rows) = response["rows"], rows.count <= Self.optimizerPageSize,
                  case .flag = response["hasMore"],
                  Set(rows.map(\.optimizerRelative)).count == rows.count,
                  rows.allSatisfy({ parent.child(named: $0["name"].string)?.relative == $0.optimizerRelative })
            else { throw AdminFailure.invalid }
        case .optimizerHistory:
            guard case .array(let rows) = response["rows"],
                  Set(rows.map(\.optimizerRunID)).count == rows.count,
                  rows.allSatisfy({ !$0.optimizerRunID.isEmpty && !$0["updatedUtc"].string.isEmpty })
            else { throw AdminFailure.invalid }
        case .optimizerFindings, .optimizerFinding:
            guard case .array(let rows) = response["rows"], rows.count <= Self.optimizerPageSize,
                  case .number = response["total"], response["total"].int >= rows.count,
                  Set(rows.map(\.optimizerID)).count == rows.count,
                  rows.allSatisfy({ $0.hasFindingID
                      && [.flag(true), .flag(false)].contains($0["dismissed"]) })
            else { throw AdminFailure.invalid }
            if case let .optimizerFinding(id, inventory) = self {
                guard rows.count == 1, rows[0].optimizerID == id,
                      (rows[0]["category"].string == "inventory") == inventory else { throw AdminFailure.conflict }
                return rows[0]
            }
            if case let .optimizerFindings(_, dismissed, inventory) = self,
               rows.contains(where: { $0["dismissed"].bool != dismissed || ($0["category"].string == "inventory") != inventory }) {
                throw AdminFailure.invalid
            }
        #endif
        case .keys:
            guard case .array = response["Items"] else { throw AdminFailure.invalid }
            return response["Items"]
        default:
            guard case .array = response else { throw AdminFailure.invalid }
        }
        return response
    }
}

#if !os(tvOS)
/// Only opaque root identifiers and relative components returned by the plugin cross this boundary.
nonisolated struct OptimizerFolder: Hashable {
    static let maxCount = 64
    let library: String
    let root: String
    let relative: String

    init(library: String, root: String, relative: String = "") {
        self.library = library
        self.root = root
        self.relative = relative
    }

    init?(_ value: AdminJSON) {
        guard case .text(let path) = value["relative"], path.utf16.count <= 1024,
              !value["libraryId"].string.isEmpty, !value["rootId"].string.isEmpty,
              path.isEmpty || path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ Self.validName(String($0)) }) else { return nil }
        self.init(library: value["libraryId"].string, root: value["rootId"].string, relative: path)
    }

    private static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." &&
            name.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "/\\:"))) == nil
    }

    var json: AdminJSON {
        .object(["libraryId": .text(library), "rootId": .text(root), "relative": .text(relative)])
    }

    func child(named name: String) -> Self? {
        guard Self.validName(name) else { return nil }
        let path = relative.isEmpty ? name : relative + "/" + name
        guard path.utf16.count <= 1024 else { return nil }
        return Self(library: library, root: root, relative: path)
    }

    func contains(_ other: Self) -> Bool {
        library == other.library && root == other.root &&
            (relative.isEmpty || relative == other.relative || other.relative.hasPrefix(relative + "/"))
    }

    func toggled(in folders: [Self]) -> [Self]? {
        if folders.contains(self) { return folders.filter { $0 != self } }
        guard !folders.contains(where: { $0.contains(self) }) else { return nil }
        let kept = folders.filter { !contains($0) }
        return kept.count < Self.maxCount ? kept + [self] : nil
    }
}

nonisolated extension AdminJSON {
    // The plugin contract is camelCase. Jellyfin's own Id and Name fields are PascalCase.
    var optimizerID: String { self["id"].string }
    var optimizerRunID: String { self["runId"].string }
    var optimizerCanResume: Bool {
        guard self["running"].bool, self["paused"].bool, self["canResume"].bool,
              !self["reducedLoad"].bool, case .text(let id) = self["runId"] else { return false }
        return id.utf8.count == 32 && id.allSatisfy { $0.isASCII && $0.isHexDigit }
    }
    var optimizerRelative: String { self["relative"].string }
    var optimizerExtended: Bool { ["folders", "startAt", "limit"].contains { fields[$0] != nil } }
    var optimizerRangeValid: Bool {
        guard case .number = self["startAt"], case .number = self["limit"],
              let start = Int(self["startAt"].string), let limit = Int(self["limit"].string) else { return false }
        return (1...10_000_000).contains(start) && (0...100_000).contains(limit)
    }
    var optimizerFolders: [OptimizerFolder] { self["folders"].rows.compactMap(OptimizerFolder.init) }
    var optimizerRoots: Set<OptimizerFolder> {
        Set(self["libraries"].rows.flatMap { library in
            library["roots"].rows.map { OptimizerFolder(library: library.optimizerID, root: $0.optimizerID) }
        })
    }
    func sameOptimizerScope(as other: Self) -> Bool {
        optimizerSelection == other.optimizerSelection && optimizerLanguages == other.optimizerLanguages &&
            self["revision"] == other["revision"] && optimizerExtended == other.optimizerExtended && self["startAt"] == other["startAt"] &&
            self["limit"] == other["limit"] && optimizerRoots == other.optimizerRoots &&
            Set(optimizerFolders) == Set(other.optimizerFolders)
    }
    var hasFindingID: Bool { optimizerID.count == 64 && optimizerID.allSatisfy { $0.isASCII && $0.isHexDigit } }
    var optimizerLanguages: Set<String> { Set(self["keepLanguages"].rows.map(\.string)) }
    var optimizerSelection: [String] {
        self["libraries"].rows.filter { $0["enabled"].bool }.map(\.optimizerID).sorted()
    }
}
#endif
