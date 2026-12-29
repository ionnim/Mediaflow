import Foundation

/// Release metadata shared by the Jellyfin response and the offline carousel.
nonisolated struct TopShelfItem: Codable, Sendable {
    let id: String
    let name: String
    let type: TopShelfItemType
    let imageTags: TopShelfImageTags?
    let backdropImageTags: [String]?
    let providerIds: [String: String]?
    var premiereDate: String?
    var locationType: String?
    var isPlaceHolder: Bool?
    var localTrailerCount: Int?
    var etag: String?
    /// The secondary server this came from in a combined shelf (upstream #218), stamped after the
    /// fetch rather than read off `ServerId`: two servers cloned from one setup can share that.
    /// nil for the active server. Not a Jellyfin field; it only round-trips through the cache.
    var sourceServerID: String?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case type = "Type"
        case imageTags = "ImageTags"
        case backdropImageTags = "BackdropImageTags"
        case providerIds = "ProviderIds"
        case premiereDate = "PremiereDate"
        case locationType = "LocationType"
        case isPlaceHolder = "IsPlaceHolder"
        case localTrailerCount = "LocalTrailerCount"
        case etag = "Etag"
        // Existing offline Top Shelf caches use this key to route an item to its server.
        case sourceServerID = "SodaliteSourceServerID"
    }
}

nonisolated enum TopShelfItemType: String, Codable, Sendable {
    case movie = "Movie"
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = TopShelfItemType(rawValue: raw) ?? .unknown
    }
}

nonisolated struct TopShelfImageTags: Codable, Sendable {
    let primary: String?
    let thumb: String?
    var logo: String?

    enum CodingKeys: String, CodingKey {
        case primary = "Primary"
        case thumb = "Thumb"
        case logo = "Logo"
    }
}

nonisolated extension TopShelfItem {
    /// Keep a secondary server’s copy distinct even when the item IDs match.
    var shelfKey: String {
        sourceServerID.map { "\(id)-\($0)" } ?? id
    }

    func stamped(serverID: String?) -> TopShelfItem {
        var copy = self
        copy.sourceServerID = serverID
        return copy
    }
}
