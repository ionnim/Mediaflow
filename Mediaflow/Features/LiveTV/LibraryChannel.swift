import Foundation

nonisolated enum LibraryChannelSource: Codable, Hashable, Sendable {
    case all, favorites, movies, episodes
    case library(String)
    case genres([String])
    case series(String)
    case item(String)
    case lineup([String])
    case titles([String])
    case collection(id: String, name: String, itemIDs: [String])
    case automatic(String)
}

nonisolated enum LibraryChannelOrder: String, Codable, Hashable, Sendable {
    case shuffled, seriesOrder, guideOrder
}

nonisolated enum LibraryChannelLogoColor: String, CaseIterable, Codable, Sendable {
    case white, graphite, red, orange, yellow, green, cyan, blue, purple, pink
}

nonisolated struct LibraryChannel: Codable, Equatable, Identifiable, Sendable {
    static let favoritesID = "favorites"
    var id = UUID().uuidString
    var name: String
    var symbol = "tv"
    var logoData: Data?
    var logoColor: LibraryChannelLogoColor?
    var hasCustomLogo: Bool?
    var source: LibraryChannelSource = .all
    var order: LibraryChannelOrder = .shuffled
    var isHidden = false
    var isExample = false
    var sourceChannelID: String?
    var sourceImageTag: String?
    var sourceNumber: String?
    var anchor: Date?
    var suggestedItemIDs: Set<String>?
    var week: LibraryChannelWeek?

    static let favorites = LibraryChannel(id: favoritesID, name: "Моё избранное", symbol: "heart.fill", source: .favorites)

    var mediaflowLogoColor: LibraryChannelLogoColor? {
        if let logoColor { return logoColor }
        return sourceChannelID == nil && sourceNumber == nil && UUID(uuidString: id) != nil ? .white : nil
    }
}

extension LibraryChannel {
    private static let guidePrefix = "library-channel:"

    var guideID: String { Self.guidePrefix + id }

    static func id(fromGuideID guideID: String) -> String? {
        guard guideID.hasPrefix(guidePrefix) else { return nil }
        return String(guideID.dropFirst(guidePrefix.count))
    }

    var guideChannel: JellyfinChannel {
        JellyfinChannel(id: guideID, name: name, channelNumber: sourceNumber, imageTags: nil,
                        currentProgram: nil, userData: nil)
    }
}

nonisolated struct LibraryChannelPlaybackContext: Sendable {
    let channel: LibraryChannel
    let schedule: LibraryChannelSchedule
    let logoURL: URL?
    var store: LibraryChannelStore?

    @MainActor var currentSchedule: LibraryChannelSchedule {
        guard schedule.isShared, let store else { return schedule }
        return store.schedule(for: channel)
    }
}

nonisolated struct LibraryChannelOption: Identifiable, Sendable {
    let source: LibraryChannelSource
    let name: String
    let symbol: String
    var id: LibraryChannelSource { source }
}

nonisolated struct LibraryChannelProgram: Identifiable, Sendable {
    let item: JellyfinItem
    let start: Date
    let end: Date
    var id: Date { start }
    static let unavailableID = "etv.unavailable"
    var isUnavailable: Bool { item.id == Self.unavailableID }
    var title: String {
        guard item.type == .episode else { return item.name }
        return EpisodeMetadataFormatter.label(seriesName: item.seriesName, season: item.parentIndexNumber,
                                              episode: item.indexNumber, title: item.name)
    }
}

extension LibraryChannelProgram {
    func guideProgram(channel: LibraryChannel, serverID: String) -> JellyfinProgram {
        let isEpisode = item.type == .episode
        let startMilliseconds = Int64((start.timeIntervalSinceReferenceDate * 1000).rounded())
        let familyGenres = ["family", "kids", "семейный", "детский"]
        return JellyfinProgram(
            id: "\(channel.guideID)/\(startMilliseconds)/\(item.id)",
            channelId: channel.guideID, channelName: channel.name,
            name: isEpisode ? item.seriesName ?? item.name : item.name,
            overview: item.overview, startDate: start, endDate: end, genres: item.genres,
            imageTags: item.imageTags?.primary.map { ["Primary": $0] },
            isLive: nil, isNews: nil, isMovie: item.type == .movie, isSeries: isEpisode,
            isKids: item.genres?.contains { familyGenres.contains($0.guideFolded) }, isSports: nil,
            seriesName: item.seriesName, parentIndexNumber: item.parentIndexNumber,
            indexNumber: item.indexNumber, episodeTitle: isEpisode ? item.name : nil,
            timerId: nil, seriesTimerId: nil, productionYear: item.productionYear,
            serverID: serverID, libraryItemID: isUnavailable ? nil : item.id)
    }
}

/// The guide and player use the same boundaries. ETV has a finite server timeline.
/// Local channels use a repeating cycle or the viewer's weekly schedule.
nonisolated struct LibraryChannelSchedule: Sendable {
    let revision = UUID()
    private let slots: [(video: LibraryChannelVideo, endMilliseconds: Double)]
    private let anchor: Date
    private let weeklySchedule: LibraryChannelWeeklySchedule?
    private let broadcasts: [LibraryChannelProgram]?
    var isShared: Bool { broadcasts != nil }
    var itemCount: Int { broadcasts?.count ?? slots.count }
    var cycleItems: [JellyfinItem] {
        guard let broadcasts else { return slots.map { $0.video.item } }
        var seen = Set<String>()
        return broadcasts.compactMap { !$0.isUnavailable && seen.insert($0.item.id).inserted ? $0.item : nil }
    }

    init(broadcasts: [LibraryChannelProgram]) {
        self.broadcasts = broadcasts
        slots = []
        anchor = .distantPast
        weeklySchedule = nil
    }

    init(videos: [LibraryChannelVideo], channel: LibraryChannel, anchor: Date = Date(timeIntervalSinceReferenceDate: 0)) {
        let sorted: [LibraryChannelVideo]
        switch channel.order {
        case .guideOrder:
            sorted = videos
        case .seriesOrder:
            sorted = videos.sorted { lhs, rhs in
                let a = lhs.item, b = rhs.item
                return (a.seriesName ?? a.name, a.seriesId ?? "", a.parentIndexNumber ?? 0, a.indexNumber ?? 0, a.id) <
                       (b.seriesName ?? b.name, b.seriesId ?? "", b.parentIndexNumber ?? 0, b.indexNumber ?? 0, b.id)
            }
        case .shuffled:
            // Swift's Hasher is reseeded at every launch. FNV-1a is just a stable ordering key.
            let seed = Self.hash(channel.id, seed: 14_695_981_039_346_656_037)
            sorted = videos.map { (Self.hash($0.item.id, seed: seed), $0) }
                .sorted { ($0.0, $0.1.item.id) < ($1.0, $1.1.item.id) }
                .map(\.1)
        }
        self.init(orderedVideos: sorted, anchor: channel.anchor ?? anchor, week: channel.week)
    }

    init(orderedVideos: [LibraryChannelVideo], anchor: Date?, week: LibraryChannelWeek? = nil) {
        broadcasts = nil
        self.anchor = anchor ?? Date(timeIntervalSinceReferenceDate: 0)
        weeklySchedule = week.map { LibraryChannelWeeklySchedule(week: $0, videos: orderedVideos) }
        var end = 0.0
        slots = orderedVideos.map { video in
            end += video.milliseconds
            return (video, end)
        }
    }

    private static func hash(_ text: String, seed: UInt64) -> UInt64 {
        text.utf8.reduce(seed) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
    }

    /// Bounds guide work if an imported item has an implausibly short runtime.
    func programs(in window: Range<Date>) -> [LibraryChannelProgram] {
        guard !window.isEmpty else { return [] }
        return programs(at: window.lowerBound, count: 2048, before: window.upperBound)
    }

    func currentProgram(at date: Date) -> LibraryChannelProgram? {
        guard let program = programs(at: date, count: 1).first, program.start <= date else { return nil }
        return program
    }

    func programs(at date: Date, count: Int, before endDate: Date = .distantFuture) -> [LibraryChannelProgram] {
        if let broadcasts {
            guard count > 0 else { return [] }
            var low = 0, high = broadcasts.count
            while low < high {
                let mid = low + (high - low) / 2
                if broadcasts[mid].end <= date { low = mid + 1 } else { high = mid }
            }
            return Array(broadcasts[low...].prefix(count).prefix { $0.start < endDate })
        }
        if let weeklySchedule { return weeklySchedule.programs(at: date, count: count, before: endDate) }
        guard count > 0, let cycle = slots.last?.endMilliseconds else { return [] }
        var cycleStart = floor(date.timeIntervalSince(anchor) * 1000 / cycle) * cycle
        func boundary(_ milliseconds: Double) -> Date {
            anchor.addingTimeInterval((cycleStart + milliseconds) / 1000)
        }
        // Correct a rounded quotient at an exact cycle boundary before searching [start, end).
        if boundary(0) > date { cycleStart -= cycle }
        if boundary(cycle) <= date { cycleStart += cycle }
        var low = 0, high = slots.count
        while low < high {
            let mid = low + (high - low) / 2
            if boundary(slots[mid].endMilliseconds) <= date { low = mid + 1 } else { high = mid }
        }
        var index = low
        var programs: [LibraryChannelProgram] = []
        for _ in 0..<count {
            let start = boundary(index == 0 ? 0 : slots[index - 1].endMilliseconds)
            guard start < endDate else { break }
            let slot = slots[index]
            programs.append(.init(item: slot.video.item,
                                  start: start,
                                  end: boundary(slot.endMilliseconds)))
            index += 1
            if index == slots.count {
                cycleStart += cycle
                index = 0
            }
        }
        return programs
    }
}

/// Store the actual server timeline separately from the viewer's repeating local channels.
/// Redacted slots retain only their time. Never archive playback sources or profile data.
nonisolated struct ETVScheduleSnapshot: Codable, Sendable {
    let fetchedAt: Date
    let clockOffset: TimeInterval
    let guide: ETVGuide
    // A cold start may be interrupted after the current programs have been saved.
    let pendingTitleIDs: Set<String>
    let items: [String: LibraryChannelScheduleSnapshot.CachedItem]
}

/// Store one cycle per channel so the two-day guide can still move with the clock on reopening.
nonisolated struct LibraryChannelScheduleSnapshot: Codable, Sendable {
    let fetchedAt: Date
    let lineups: [String: Lineup]
    let items: [String: CachedItem]
    let usesUnratedExamples: Bool

    struct Definition: Codable, Equatable, Sendable {
        let source: LibraryChannelSource
        let order: LibraryChannelOrder
        let anchor: Date?
        let isExample: Bool
        let automaticNumber: String?
        let week: LibraryChannelWeek?

        init(_ channel: LibraryChannel, automaticNumber: String?) {
            source = channel.source
            order = channel.order
            anchor = channel.anchor
            isExample = channel.isExample
            self.automaticNumber = automaticNumber
            week = channel.week
        }
    }

    struct Lineup: Codable, Sendable {
        let definition: Definition
        let itemIDs: [String]
    }

    /// Persistent guide metadata. Jellyfin supplies and authorizes playback sources at tune time.
    struct CachedItem: Codable, Sendable {
        let id: String
        let name: String
        let type: String
        let runTimeTicks: Int64?
        let seriesName: String?
        let seriesId: String?
        let seasonId: String?
        let parentIndexNumber: Int?
        let indexNumber: Int?
        let productionYear: Int?
        let overview: String?
        let genres: [String]?
        let primaryImageTag: String?
        let backdropImageTags: [String]?
        let parentBackdropImageTags: [String]?
        let seriesPrimaryImageTag: String?

        @MainActor init(_ item: JellyfinItem) {
            id = item.id
            name = item.name
            type = item.type.rawValue
            runTimeTicks = item.runTimeTicks
            seriesName = item.seriesName
            seriesId = item.seriesId
            seasonId = item.seasonId
            parentIndexNumber = item.parentIndexNumber
            indexNumber = item.indexNumber
            productionYear = item.productionYear
            overview = item.overview
            genres = item.genres
            primaryImageTag = item.imageTags?.primary
            backdropImageTags = item.backdropImageTags
            parentBackdropImageTags = item.parentBackdropImageTags
            seriesPrimaryImageTag = item.seriesPrimaryImageTag
        }

        @MainActor func video(serverID: String) -> LibraryChannelVideo? {
            LibraryChannelVideo(JellyfinItem(
                id: id, name: name, type: ItemType(rawValue: type) ?? .unknown, overview: overview,
                seriesName: seriesName, seriesId: seriesId, seasonId: seasonId, parentIndexNumber: parentIndexNumber,
                indexNumber: indexNumber, productionYear: productionYear, runTimeTicks: runTimeTicks, genres: genres,
                primaryImageTag: primaryImageTag, backdropImageTags: backdropImageTags,
                parentBackdropImageTags: parentBackdropImageTags, seriesPrimaryImageTag: seriesPrimaryImageTag,
                serverID: serverID))
        }
    }
}

/// Presets sharing a library retain references to the same (potentially large) Jellyfin DTOs.
nonisolated final class LibraryChannelVideo: Sendable {
    let item: JellyfinItem
    let milliseconds: Double

    @MainActor init?(_ item: JellyfinItem) {
        guard [.movie, .episode, .video].contains(item.type), !item.isVirtual,
              let ticks = item.runTimeTicks, ticks > 0 else { return nil }
        self.item = item
        milliseconds = max(1, (Double(ticks) / 10_000).rounded())
    }
}
