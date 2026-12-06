import Foundation

struct StatisticsLibraryFolder: Decodable, Identifiable {
    let name: String
    let itemID: String
    let collectionType: String?
    var id: String { itemID }
    enum CodingKeys: String, CodingKey { case name = "Name", itemID = "ItemId", collectionType = "CollectionType" }
}

struct StatisticsLibraryRow: Identifiable {
    let id: String
    let name: String
    let type: String
    let totalItems: Int
    let scannedItems: Int
    let knownBytes: Int64
    let unknownSizes: Int
    let versions: Int
    let complete: Bool

    var localizedType: String {
        switch LibraryType(rawValue: type) ?? .unknown {
        case .movies: String(localized: "search.mobile.movies")
        case .tvshows: String(localized: "search.mobile.shows")
        case .music: String(localized: "tab.music")
        case .books: String(localized: "stats.library.type.books", defaultValue: "Books")
        case .homevideos: String(localized: "stats.library.type.homeVideos", defaultValue: "Home videos")
        case .boxsets: String(localized: "home.collections")
        case .playlists: String(localized: "home.playlists")
        case .unknown: type
        }
    }
}

struct StatisticsLibrarySnapshot {
    let libraries: [StatisticsLibraryRow]
    let logicalItems: Int
    let movies: Int
    let episodes: Int
    let series: Int
    let knownBytes: Int64
    let versions: Int
    let unknownSizes: Int
    let genres: [GenreCount]
    let resolutions: [GenreCount]
    let videoCodecs: [GenreCount]
    let audioCodecs: [GenreCount]
    let audioChannels: [GenreCount]
    let additions: [GenreCount]
    let recent: [JellyfinItem]
    let complete: Bool
    let fetchedAt: Date
}

/// A snapshot of catalog metadata, never disk usage or historical inventory. Files shared by
/// versions/libraries count once by exact path (source id fallback), allocated to the first
/// library in name/id order. Paths stay in this temporary accumulator and are not persisted.
struct StatisticsLibraryAccumulator {
    private var itemIDs = Set<String>()
    private var fileIDs = Set<String>()
    private var seriesIDs = Set<String>()
    private var items: [JellyfinItem] = []
    private var rows: [StatisticsLibraryRow] = []
    private var bytes: Int64 = 0
    private var versions = 0
    private var unknown = 0
    private var genres: [String: Int] = [:]
    private var resolutions: [String: Int] = [:]
    private var video: [String: Int] = [:]
    private var audio: [String: Int] = [:]
    private var channels: [String: Int] = [:]
    private var additions: [String: Int] = [:]

    mutating func add(folder: StatisticsLibraryFolder, items incoming: [JellyfinItem], total: Int, complete: Bool) {
        let previousBytes = bytes, previousVersions = versions, previousUnknown = unknown
        for item in incoming where !item.isVirtual && itemIDs.insert(item.id).inserted {
            items.append(item)
            if item.type == .episode, let series = item.seriesId { seriesIDs.insert(series) }
            for genre in Set(item.displayGenres) { genres[genre, default: 0] += 1 }
            if let date = item.dateCreated, date.count >= 10 {
                additions[String(date.prefix(10)), default: 0] += 1
            }
            let sources = (item.mediaSources ?? []).filter { !$0.isPlaceholder }
            if sources.isEmpty { unknown += 1 }
            for source in sources {
                let key = source.path.flatMap { $0.isEmpty ? nil : "path:" + $0 } ?? "source:" + source.id
                guard fileIDs.insert(key).inserted else { continue }
                versions += 1
                if let size = source.size, size >= 0 {
                    let sum = bytes.addingReportingOverflow(size)
                    if !sum.overflow { bytes = sum.partialValue } else { unknown += 1 }
                } else { unknown += 1 }
                let streams = source.mediaStreams ?? item.mediaStreams ?? []
                let v = streams.first { $0.type == .video }
                let a = streams.first { $0.type == .audio && $0.isDefault == true }
                    ?? streams.first { $0.type == .audio }
                if let v {
                    let quality: String
                    if let width = v.width, let height = v.height, width > 0, height > 0 {
                        let longSide = max(width, height), shortSide = min(width, height)
                        // Width preserves cinema crops (3840×1600, 1920×800); 2560×1440
                        // is QHD, not 4K. Treat rotated files the same as landscape files.
                        let bucket = longSide >= 3840 || shortSide >= 2160 ? "4K+"
                            : shortSide > 1080 ? "1440p"
                            : longSide >= 1920 || shortSide > 720 ? "1080p"
                            : longSide >= 1280 || shortSide > 576 ? "720p" : "SD"
                        quality = v.isInterlaced == true ? bucket.replacingOccurrences(of: "p", with: "i") : bucket
                    } else { quality = "—" }
                    resolutions[quality, default: 0] += 1
                    video[v.codec?.uppercased() ?? "—", default: 0] += 1
                }
                if let a {
                    audio[a.codec?.uppercased() ?? "—", default: 0] += 1
                    channels[a.channels.map(String.init) ?? "—", default: 0] += 1
                }
            }
        }
        rows.append(StatisticsLibraryRow(id: folder.id, name: folder.name, type: folder.collectionType ?? "—",
            totalItems: total, scannedItems: incoming.count, knownBytes: bytes - previousBytes,
            unknownSizes: unknown - previousUnknown, versions: versions - previousVersions, complete: complete))
    }

    func snapshot() -> StatisticsLibrarySnapshot {
        StatisticsLibrarySnapshot(libraries: rows, logicalItems: items.count,
            movies: items.filter { $0.type == .movie }.count, episodes: items.filter { $0.type == .episode }.count,
            series: seriesIDs.count, knownBytes: bytes, versions: versions, unknownSizes: unknown,
            genres: counts(genres), resolutions: counts(resolutions), videoCodecs: counts(video),
            audioCodecs: counts(audio), audioChannels: counts(channels), additions: counts(additions).sorted { $0.name < $1.name },
            recent: Array(items.sorted { ($0.dateCreated ?? "", $0.id) > ($1.dateCreated ?? "", $1.id) }.prefix(12)),
            complete: rows.allSatisfy(\.complete), fetchedAt: .now)
    }

    private func counts(_ values: [String: Int]) -> [GenreCount] {
        values.map { GenreCount(name: $0.key, count: $0.value) }
            .sorted { $0.count == $1.count ? $0.name < $1.name : $0.count > $1.count }
    }
}
