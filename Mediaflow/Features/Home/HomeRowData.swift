import SwiftUI

enum HomeSection: Identifiable {
    case media(HomeRowData)
    case watchlist
    case tags(HomeTagRowData)
    case discoverProviders
    case libraries([JellyfinLibrary])

    var id: String {
        switch self {
        case .media(let data): data.id
        case .watchlist: HomeRowType.watchlist.rawValue
        case .tags(let data): data.id
        case .discoverProviders: "discoverProviders"
        case .libraries: "myMedia"
        }
    }
}

struct HomeRowData: Identifiable, Sendable, Codable {
    let type: HomeRowType
    // `var` so HomeViewModel can patch resume progress in place from the playback-stop payload without a full row re-fetch (issue #24). In-place patching keeps the ids, so it cannot break the uniqueness the init establishes.
    var items: [JellyfinItem]
    /// Keep the source of each episode across a cache restore. A position of zero alone
    /// cannot tell whether Jellyfin returned an episode in Resume or Next Up.
    struct NextEpisode: Sendable, Codable, Equatable {
        let lastPlayedDate: String?
    }
    let nextEpisodes: [String: NextEpisode]?
    var libraryID: String? = nil
    var libraryName: String? = nil
    /// The server a per-library row belongs to; nil on a row merged from several (upstream #85).
    var serverID: String? = nil
    /// The library's `CollectionType` on a per-library row: "boxsets" makes it a collection shelf
    /// titled with the library's own name rather than "Latest in".
    var collectionType: String? = nil

    /// Ids are unique here (per server, `originKey`), first occurrence wins, because the row renders through `ForEach(items)`
    /// and SwiftUI gives undefined layout when two children claim one identity: the second one
    /// reserves its slot in the LazyHStack and draws nothing (measured on device: two blank cards
    /// mid-row in Latest Series). It is the row builder that can produce a repeat, not the caller's mistake:
    /// Latest Series round-robins one Latest query PER LIBRARY, so a series that lives in two of
    /// them arrives twice by construction. Guaranteed here rather than at that merge, because every
    /// row type reaches the same ForEach and only this type is between all of them and the view.
    init(
        type: HomeRowType,
        items: [JellyfinItem],
        libraryID: String? = nil,
        libraryName: String? = nil,
        serverID: String? = nil,
        collectionType: String? = nil,
        nextEpisodes: [String: NextEpisode]? = nil
    ) {
        self.type = type
        var seen = Set<String>()
        self.items = items.filter { seen.insert($0.originKey).inserted }
        self.nextEpisodes = nextEpisodes?.filter { seen.contains($0.key) }
        if type == .continueWatching, let nextEpisodes, !nextEpisodes.isEmpty {
            // Swift's stable sort preserves server order for ties and undated episodes.
            self.items.sort { lhs, rhs in
                let left = nextEpisodes[lhs.originKey]?.lastPlayedDate ?? lhs.userData?.lastPlayedDate
                let right = nextEpisodes[rhs.originKey]?.lastPlayedDate ?? rhs.userData?.lastPlayedDate
                return (left ?? "") > (right ?? "")
            }
        }
        self.libraryID = libraryID
        self.libraryName = libraryName
        self.serverID = serverID
        self.collectionType = collectionType
    }

    /// Decoding routes through the init above instead of filling the properties directly, so a feed
    /// read back from disk (upstream #117) carries the same uniqueness guarantee as one built from a
    /// fetch. A persisted entry was written deduped, which is exactly why the guarantee must not
    /// depend on that having been true.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            type: try container.decode(HomeRowType.self, forKey: .type),
            items: try container.decode([JellyfinItem].self, forKey: .items),
            libraryID: try container.decodeIfPresent(String.self, forKey: .libraryID),
            libraryName: try container.decodeIfPresent(String.self, forKey: .libraryName),
            serverID: try container.decodeIfPresent(String.self, forKey: .serverID),
            collectionType: try container.decodeIfPresent(String.self, forKey: .collectionType),
            nextEpisodes: try container.decodeIfPresent([String: NextEpisode].self, forKey: .nextEpisodes)
        )
    }

    var nextUpItems: [JellyfinItem] {
        guard let nextEpisodes else { return [] }
        return items.filter { nextEpisodes[$0.originKey] != nil }
    }

    /// Project the rows already on screen (or on disk) into the selected layout without
    /// waiting for the next pair of requests. The resume copy wins a duplicate.
    static func playbackLayout(_ rows: [Self], merged: Bool) -> [Self] {
        let resume = rows.first { $0.type == .continueWatching }
        let next = rows.first { $0.type == .nextUp }
        if merged, let next {
            let resumed = resume?.items ?? []
            let existing = Set(resumed.map(\.originKey))
            var transferred: [String: NextEpisode] = [:]
            for item in next.items where !existing.contains(item.originKey) {
                transferred[item.originKey] = next.nextEpisodes?[item.originKey]
                    ?? NextEpisode(lastPlayedDate: item.userData?.lastPlayedDate)
            }
            let combined = Self(type: .continueWatching, items: resumed + next.items,
                                serverID: resume?.serverID ?? next.serverID, nextEpisodes: transferred)
            var result = rows.filter { $0.type != .nextUp }
            if let index = result.firstIndex(where: { $0.type == .continueWatching }) {
                result[index] = combined
            } else {
                result.append(combined)
            }
            return result
        }
        guard !merged, let resume, let origins = resume.nextEpisodes else { return rows }
        var result = rows.filter { !$0.type.isPlaybackRow }
        let unfinished = resume.items.filter { origins[$0.originKey] == nil }
        if !unfinished.isEmpty {
            result.append(Self(type: .continueWatching, items: unfinished, serverID: resume.serverID))
        }
        let episodes = resume.nextUpItems
        if !episodes.isEmpty {
            result.append(Self(type: .nextUp, items: episodes, serverID: resume.serverID, nextEpisodes: origins))
        }
        return result
    }

    var isCollectionShelf: Bool { type == .libraryLatest && collectionType == "boxsets" }

    var id: String {
        if type == .libraryLatest, let libraryID {
            return "libraryLatest:\(libraryID)"
        }
        return type.rawValue
    }
}

struct HomeTagRowData: Identifiable, Sendable {
    let type: HomeRowType
    let tags: [TagCardData]

    var id: String { type.rawValue }
}
