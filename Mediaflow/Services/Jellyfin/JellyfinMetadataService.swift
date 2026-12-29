import Foundation

@MainActor
protocol JellyfinMetadataServiceProtocol {
    /// The item's values as the server stores them, read fresh past any cache.
    func editableMetadata(userID: String, itemID: String) async throws -> EditableMetadata
    /// Writes the fields that differ from `original` and locks them, so the next refresh keeps the
    /// hand edit. Unchanged fields keep their latest server values.
    func saveMetadata(userID: String, itemID: String, from original: MetadataDraft, to edited: MetadataDraft) async throws
    /// Whether Identify works for this kind of item on this server.
    func canIdentify(_ kind: ItemType) -> Bool
    /// The titles the server's providers offer for a name and an optional year.
    func identifyCandidates(itemID: String, kind: ItemType, name: String, year: Int?) async throws -> [MetadataMatch]
    /// Matches the item to `match` and fetches its metadata.
    func applyMatch(_ match: MetadataMatch, itemID: String, replacesImages: Bool) async throws -> String
    /// Queues a fresh fetch from the providers. The server runs it in the background, so the new
    /// values can land a few seconds after this returns.
    func refreshMetadata(itemID: String, mode: MetadataRefreshMode) async throws
}

@MainActor
final class JellyfinMetadataService: JellyfinMetadataServiceProtocol {
    private let client: JellyfinClient

    private let sessionIsCurrent: () -> Bool

    init(client: JellyfinClient, sessionIsCurrent: @escaping () -> Bool) {
        self.sessionIsCurrent = sessionIsCurrent
        self.client = client
    }

    func editableMetadata(userID: String, itemID: String) async throws -> EditableMetadata {
        let item = try await fullItem(userID: userID, itemID: itemID)
        let kind = item["Type"]?.stringValue.flatMap(ItemType.init(rawValue:)) ?? .unknown
        return EditableMetadata(
            itemID: itemID,
            kind: kind,
            draft: JellyfinMetadataMapping.draft(from: item),
            fields: JellyfinMetadataMapping.fields(for: kind)
        )
    }

    /// Reads the item again right before the write, so a change made elsewhere since the editor
    /// opened (a refresh, the web editor) survives in every field this edit leaves alone.
    func saveMetadata(userID: String, itemID: String, from original: MetadataDraft, to edited: MetadataDraft) async throws {
        guard !edited.changedFields(from: original).isEmpty else { return }
        let item = try await fullItem(userID: userID, itemID: itemID)
        var updated = JellyfinMetadataMapping.applying(edited, over: original, to: item)
        // Jellyfin 12.4 returns generated seek previews on GET but fails to deserialize
        // TrickplayInfoDto on POST. Omit only this read-only manifest from the write.
        updated["Trickplay"] = nil
        try await client.request(endpoint: JellyfinMetadataEndpoint.update(itemID: itemID, payload: .object(updated)),
                                 sessionIsCurrent: sessionIsCurrent)
    }

    func canIdentify(_ kind: ItemType) -> Bool {
        JellyfinMetadataMapping.searchType(for: kind) != nil
    }

    func identifyCandidates(itemID: String, kind: ItemType, name: String, year: Int?) async throws -> [MetadataMatch] {
        guard let type = JellyfinMetadataMapping.searchType(for: kind) else { return [] }
        let results = try await client.request(
            endpoint: JellyfinMetadataEndpoint.remoteSearch(
                type: type, payload: JellyfinMetadataMapping.searchPayload(itemID: itemID, name: name, year: year)),
            responseType: [JSONValue].self, sessionIsCurrent: sessionIsCurrent
        )
        return JellyfinMetadataMapping.matches(from: results)
    }

    func applyMatch(_ match: MetadataMatch, itemID: String, replacesImages: Bool) async throws -> String {
        try await client.request(endpoint: JellyfinMetadataEndpoint.applyMatch(
            itemID: itemID, replaceAllImages: replacesImages, payload: JellyfinMetadataMapping.applyPayload(match)),
            sessionIsCurrent: sessionIsCurrent)
        return itemID
    }

    func refreshMetadata(itemID: String, mode: MetadataRefreshMode) async throws {
        try await client.request(endpoint: JellyfinMetadataEndpoint.refresh(
            itemID: itemID, replaceAllMetadata: mode == .replaceAll),
            sessionIsCurrent: sessionIsCurrent)
    }

    private func fullItem(userID: String, itemID: String) async throws -> [String: JSONValue] {
        let value = try await client.request(
            endpoint: JellyfinMetadataEndpoint.item(userID: userID, itemID: itemID), responseType: JSONValue.self,
            sessionIsCurrent: sessionIsCurrent)
        guard sessionIsCurrent() else { throw CancellationError() }
        guard let object = value.objectValue, object["Id"]?.stringValue == itemID,
              object["Name"]?.stringValue != nil, object["Type"]?.stringValue != nil else {
            throw APIError.decodingError(MetadataReadError.notAnItem)
        }
        return object
    }
}

/// The server answered the item read with something other than an item.
nonisolated enum MetadataReadError: LocalizedError {
    case notAnItem

    var errorDescription: String? {
        String(localized: "error.unexpected", defaultValue: "Something went wrong. Please try again.")
    }
}
