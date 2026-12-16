import CryptoKit
import Foundation

nonisolated struct KinopoiskImportRequest: Encodable, Sendable {
    enum Mode: String, Encodable { case watched, watchedAndRatings, ratings }
    let mode: Mode
    let profileId: String?
    let csv: Data?

    static func validID(_ value: String) -> Bool {
        (1...16).contains(value.utf8.count) && value.first != "0" && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func sourceID(from text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if validID(value) { return value }
        guard !value.isEmpty, value.utf8.count <= 1024 else { return nil }
        let address = value.contains("://") ? value : "https://" + value
        guard let url = URLComponents(string: address),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              ["kinopoisk.ru", "www.kinopoisk.ru"].contains(url.host?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        let pieces = url.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard pieces.count >= 3, pieces[0].isEmpty, pieces[1] == "user" else { return nil }
        let id = String(pieces[2])
        return validID(id) ? id : nil
    }
}

private nonisolated struct KinopoiskEndpoint: APIEndpoint {
    let input: KinopoiskImportRequest
    let path = "/Mediaflow/v1/imports/kinopoisk"
    let method = HTTPMethod.post
    let bypassesResponseCache = true
    let timeoutInterval: TimeInterval? = 225
    var body: (any Encodable & Sendable)? { input }
}

nonisolated struct KinopoiskImportResult: Decodable, Sendable {
    let rows, marked, ratingsAdded, ratingsPreserved, alreadyPlayed: Int
    let seriesSkipped, progressPreserved, unmatched, ambiguous, invalid, duplicates, errors: Int
    let interrupted: Bool
    let appliedItemIds: [UUID]?
    let excluded, previewChanged, catalogMatched: Int?
    let undo: KinopoiskUndoReceipt?
    let issues: [String: KinopoiskPreview.Title.MatchNote]?
    var skipped: Int { unmatched + ambiguous + invalid + duplicates }
}

nonisolated struct KinopoiskPreview: Decodable, Identifiable, Sendable {
    let id: UUID
    let rows, invalid, duplicates: Int
    let titles: [Title]
    let catalogMatching: Bool?

    struct Title: Decodable, Identifiable, Sendable {
        enum MatchNote: String, Decodable, Sendable { case unmatched, ambiguous, conflictingRatings }
        let key: String
        let title, originalTitle: String?
        let year, rating: Int?
        let matchNote: MatchNote?
        let candidates: [Candidate]

        var id: String { key }
        var isSeries: Bool { key.hasPrefix("series/") }
        var sourceID: String { key.split(separator: "/").last.map(String.init) ?? key }
        var sourcePosterURL: URL? {
            let id = sourceID
            guard KinopoiskImportRequest.validID(id), key == "\(isSeries ? "series" : "film")/\(id)" else { return nil }
            return URL(string: "https://st.kp.yandex.net/images/film_iphone/iphone360_\(id).jpg")
        }
        var tmdbID: Int? {
            guard let first = candidates.first?.tmdbId, candidates.allSatisfy({ $0.tmdbId == first }) else { return nil }
            return first
        }

        func skipped(for reason: MatchNote) -> Self {
            .init(key: key, title: title, originalTitle: originalTitle, year: year, rating: rating, matchNote: reason,
                  candidates: reason == .unmatched ? [] : candidates)
        }
    }

    struct Candidate: Decodable, Identifiable, Sendable {
        enum Note: String, Decodable, Sendable { case alreadyPlayed, progress, series, existing, checkFailed }
        let itemId: UUID
        let tmdbId: Int?
        let mark, rate: Bool
        let watchNote, ratingNote: Note?
        let name: String?
        let year: Int?
        let libraries: [String]

        var id: UUID { itemId }
        var changesData: Bool { mark || rate }
    }
}

nonisolated struct KinopoiskSelection: Encodable, Sendable {
    let previewId: UUID
    let excluded: [String]
    let choices: [String: UUID]
}

nonisolated struct KinopoiskCatalogReference: Hashable, Sendable, Identifiable {
    let tmdbId: Int
    let series: Bool
    let tvdbId: Int?
    let imdbId: String?

    var id: Self { self }
}

nonisolated struct KinopoiskUndoReceipt: Codable, Sendable {
    let id: UUID
    let previous: Data
}

nonisolated struct KinopoiskSavedUndo: Codable, Sendable {
    let receipt: KinopoiskUndoReceipt
    let insertedHistory: Data
}

nonisolated struct KinopoiskUndoResult: Decodable, Sendable {
    let unmarked, ratingsRemoved, preserved, errors: Int
    let restoredItemIds: [UUID]
}

private nonisolated enum KinopoiskWorkflowEndpoint: APIEndpoint {
    case preview(KinopoiskImportRequest)
    case catalog(UUID, Catalog)
    case apply(KinopoiskSelection)
    case undo(UUID)
    case discard(UUID)

    private struct Undo: Encodable, Sendable { let receiptId: UUID }

    struct Catalog: Encodable, Sendable {
        let key: String
        let series: Bool
        let tmdbId: Int
        let tvdbId: Int?
        let imdbId: String?
    }

    var path: String {
        let base = "/Mediaflow/v1/imports/kinopoisk"
        switch self {
        case .preview: return base + "/preview"
        case .catalog(let id, _): return base + "/preview/" + id.uuidString + "/catalog"
        case .apply: return base + "/apply"
        case .undo: return base + "/undo"
        case .discard(let id): return base + "/preview/" + id.uuidString
        }
    }

    var method: HTTPMethod { if case .discard = self { .delete } else { .post } }
    var bypassesResponseCache: Bool { true }
    var timeoutInterval: TimeInterval? { 225 }

    var body: (any Encodable & Sendable)? {
        switch self {
        case .preview(let input): return input
        case .catalog(_, let input): return input
        case .apply(let selection): return selection
        case .undo(let id): return Undo(receiptId: id)
        case .discard: return nil
        }
    }
}

private nonisolated struct KinopoiskItemsEndpoint: APIEndpoint {
    struct Selection: Encodable, Sendable {
        let itemIds: [UUID]
    }

    let itemIDs: [UUID]
    let path = "/Mediaflow/v1/imports/kinopoisk/items"
    let method = HTTPMethod.post
    let bypassesResponseCache = true
    var body: (any Encodable & Sendable)? { Selection(itemIds: itemIDs) }
}

enum KinopoiskImportError: LocalizedError {
    case plugin, previewPlugin, unavailable, limit, busy

    var message: LocalizedStringResource {
        switch self {
        case .unavailable: "settings.kinopoisk.guestUnavailable"
        case .limit: "settings.kinopoisk.limit"
        case .busy: "settings.kinopoisk.busy"
        case .plugin: "settings.kinopoisk.plugin"
        case .previewPlugin: "settings.kinopoisk.previewPlugin"
        }
    }

    var errorDescription: String? { String(localized: message) }
}

nonisolated struct KinopoiskReadingProgress: Equatable, Sendable {
    let page: Int
    let totalPages: Int?
}

extension JellyfinClient {
    typealias KinopoiskSourceReader = @MainActor (String, () -> Bool, (KinopoiskReadingProgress) -> Void) async throws -> Data

    static var kinopoiskSourceReader: KinopoiskSourceReader? {
        #if os(iOS) || os(macOS)
        KinopoiskRatingsReader.read
        #else
        nil
        #endif
    }

    /// Finish reading the source and verify the captured session before issuing the single import POST.
    func importKinopoisk(_ input: KinopoiskImportRequest, viewerID: String, token: String,
                         isCurrent: @escaping () -> Bool, readRatings: KinopoiskSourceReader? = JellyfinClient.kinopoiskSourceReader,
                         readingPage: (KinopoiskReadingProgress?) -> Void) async throws -> KinopoiskImportResult {
        let live = kinopoiskSession(token: token, isCurrent: isCurrent)
        let request = try await kinopoiskSource(input, feature: "kinopoiskImport", viewerID: viewerID, token: token,
                                                isCurrent: live, readRatings: readRatings, readingPage: readingPage)
        return try await self.request(endpoint: KinopoiskEndpoint(input: request), responseType: KinopoiskImportResult.self,
                                      sessionIsCurrent: live)
    }

    func previewKinopoisk(_ input: KinopoiskImportRequest, viewerID: String, token: String,
                          isCurrent: @escaping () -> Bool, readRatings: KinopoiskSourceReader? = JellyfinClient.kinopoiskSourceReader,
                          readingPage: (KinopoiskReadingProgress?) -> Void) async throws -> KinopoiskPreview {
        let live = kinopoiskSession(token: token, isCurrent: isCurrent)
        let input = try await kinopoiskSource(input, feature: "kinopoiskPreview", viewerID: viewerID, token: token,
                                             isCurrent: live, readRatings: readRatings, readingPage: readingPage)
        return try await request(endpoint: KinopoiskWorkflowEndpoint.preview(input), responseType: KinopoiskPreview.self,
                                 sessionIsCurrent: live)
    }

    func applyKinopoisk(_ selection: KinopoiskSelection, isCurrent: @escaping () -> Bool) async throws -> KinopoiskImportResult {
        try await request(endpoint: KinopoiskWorkflowEndpoint.apply(selection), responseType: KinopoiskImportResult.self,
                          sessionIsCurrent: isCurrent)
    }

    func kinopoiskCatalogMatches(previewID: UUID, key: String, reference: KinopoiskCatalogReference,
                                 isCurrent: @escaping () -> Bool) async throws -> [KinopoiskPreview.Candidate] {
        let input = KinopoiskWorkflowEndpoint.Catalog(key: key, series: reference.series, tmdbId: reference.tmdbId,
                                                      tvdbId: reference.tvdbId, imdbId: reference.imdbId)
        return try await request(endpoint: KinopoiskWorkflowEndpoint.catalog(previewID, input),
                                 responseType: [KinopoiskPreview.Candidate].self, sessionIsCurrent: isCurrent)
    }

    func undoKinopoisk(_ receiptID: UUID, isCurrent: @escaping () -> Bool) async throws -> KinopoiskUndoResult {
        try await request(endpoint: KinopoiskWorkflowEndpoint.undo(receiptID), responseType: KinopoiskUndoResult.self,
                          sessionIsCurrent: isCurrent)
    }

    func discardKinopoiskPreview(_ previewID: UUID, isCurrent: @escaping () -> Bool) async {
        try? await request(endpoint: KinopoiskWorkflowEndpoint.discard(previewID), sessionIsCurrent: isCurrent)
    }

    private func kinopoiskSession(token: String, isCurrent: @escaping () -> Bool) -> () -> Bool {
        let address = baseURL
        return { !Task.isCancelled && self.accessToken == token && self.baseURL == address && isCurrent() }
    }

    private func kinopoiskSource(_ input: KinopoiskImportRequest, feature: String, viewerID: String, token: String,
                                 isCurrent: @escaping () -> Bool, readRatings: KinopoiskSourceReader?,
                                 readingPage: (KinopoiskReadingProgress?) -> Void) async throws -> KinopoiskImportRequest {
        guard isCurrent() else { throw CancellationError() }
        guard try await mediaflowFeatures(viewerID: viewerID, token: token, isCurrent: isCurrent).contains(feature) else {
            throw feature == "kinopoiskPreview" ? KinopoiskImportError.previewPlugin : KinopoiskImportError.plugin
        }
        var request = input
        if let id = input.profileId, let readRatings {
            do {
                let bytes = try await readRatings(id, isCurrent) { readingPage($0) }
                request = .init(mode: input.mode, profileId: nil, csv: bytes)
            } catch let error as KinopoiskImportError { throw error }
            catch is CancellationError { throw CancellationError() }
            catch { throw KinopoiskImportError.unavailable }
        }
        guard isCurrent() else { throw CancellationError() }
        readingPage(nil)
        return request
    }

    /// Fetch current metadata under the same viewer's library access. The server discards inaccessible IDs.
    func kinopoiskImportedItems(_ ids: [UUID], profile: ProfileKey,
                               isCurrent: @escaping () -> Bool) async throws -> [JellyfinItem] {
        guard !ids.isEmpty else { return [] }
        let items: [JellyfinItem] = try await request(endpoint: KinopoiskItemsEndpoint(itemIDs: ids),
                                                     responseType: [JellyfinItem].self, sessionIsCurrent: isCurrent)
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }

        func key(_ value: String) -> String {
            value.replacingOccurrences(of: "-", with: "").lowercased()
        }
        let byID = Dictionary(items.filter { $0.type == .movie || $0.type == .series }.map { (key($0.id), $0) },
                              uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[key($0.uuidString)]?.stamped(serverID: profile.serverID) }
    }
}

/// Device-local history contains only library UUIDs. Compact storage also keeps tvOS defaults small.
nonisolated enum KinopoiskImportHistory {
    private static let uuidSize = MemoryLayout<uuid_t>.size

    @MainActor static func key(for profile: ProfileKey) -> String {
        "kinopoiskImportHistory.v1.\(profile.storageScope)"
    }

    @MainActor static func undoKey(for profile: ProfileKey) -> String {
        "kinopoiskImportUndo.v1.\(profile.storageScope)"
    }

    static func itemIDs(in data: Data) -> [UUID] {
        guard data.count.isMultiple(of: uuidSize) else { return [] }
        return data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: uuidSize).map { offset in
                UUID(uuid: bytes.loadUnaligned(fromByteOffset: offset, as: uuid_t.self))
            }
        }
    }

    static func merging(_ applied: [UUID], into saved: Data) -> Data {
        guard !applied.isEmpty else { return saved }
        var seen = Set<UUID>()
        let merged = (applied + itemIDs(in: saved)).filter { seen.insert($0).inserted }
        var data = Data(capacity: merged.count * uuidSize)
        for id in merged {
            withUnsafeBytes(of: id.uuid) { data.append(contentsOf: $0) }
        }
        return data
    }
}

/// A QR code opens the form on a second device. The recipient must be in the same Jellyfin profile and tap Sync.
nonisolated struct KinopoiskHandoff: Identifiable, Equatable {
    let sourceID: String
    let mode: KinopoiskImportRequest.Mode
    private let destination: String
    var id: String { url.absoluteString }
    var url: URL { URL(string: "mediaflow://kinopoisk-import/\(sourceID)/\(mode.rawValue)/\(destination)")! }

    init?(sourceID: String, mode: KinopoiskImportRequest.Mode, profile: ProfileKey) {
        guard KinopoiskImportRequest.validID(sourceID) else { return nil }
        self.sourceID = sourceID
        self.mode = mode
        destination = Self.binding(server: profile.serverID, viewer: profile.userID)
    }

    init?(url: URL) {
        guard url.absoluteString.utf8.count <= 160, url.scheme == "mediaflow", url.host == "kinopoisk-import",
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil else { return nil }
        let parts = url.pathComponents
        guard parts.count == 4, KinopoiskImportRequest.validID(parts[1]), let mode = KinopoiskImportRequest.Mode(rawValue: parts[2]),
              parts[3].wholeMatch(of: /[0-9a-f]{64}/) != nil else { return nil }
        self.sourceID = parts[1]
        self.mode = mode
        destination = parts[3]
    }

    func matches(_ profile: ProfileKey?) -> Bool {
        guard let profile else { return false }
        return destination == Self.binding(server: profile.serverID, viewer: profile.userID)
    }

    private static func binding(server: String, viewer: String) -> String {
        let ids = [server, viewer].map { $0.replacingOccurrences(of: "-", with: "").lowercased() }
        return SHA256.hash(data: Data(ids.joined(separator: ":").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
