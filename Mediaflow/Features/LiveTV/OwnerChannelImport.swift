import CryptoKit
import Foundation
import ImageIO
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Matches configured channels against the active media library.
enum OwnerChannelImport {
    static let episodeChannelNumber: String? = nil

    static func usesEpisodeGuide(for sourceNumber: String?) -> Bool {
        guard let episodeChannelNumber else { return false }
        return sourceNumber == episodeChannelNumber
    }

    private struct ArchivedProgram: Decodable {
        let title: String
        let originalTitle: String?
        let year: Int?
        let season: Int?
        let episode: Int?
        let episodeTitle: String?
        let originalEpisodeTitle: String?
    }

    private static let archive: [String: [ArchivedProgram]] = {
        guard let data = NSDataAsset(name: "OwnerChannelLineups")?.data else { return [:] }
        return (try? JSONDecoder().decode([String: [ArchivedProgram]].self, from: data)) ?? [:]
    }()

    static func archivedLineups(items: [JellyfinItem]) -> [String: [String]] {
        let index = LibraryIndex(items: items)
        return archive.mapValues { entries in
            entries.compactMap { entry in
                let titles = [entry.title, entry.originalTitle].compactMap { $0 }
                if let season = entry.season, let episode = entry.episode {
                    let episodeTitles = [entry.episodeTitle, entry.originalEpisodeTitle].compactMap { $0 }
                    return index.matchEpisode(series: titles, season: season, episode: episode,
                                              titles: episodeTitles)?.id
                }
                return index.matchMovie(titles: titles, year: entry.year)?.id
            }
        }
    }

    private static let unnumberedLogoAssets: [String: String] = [
        LibraryChannelCatalog.fantasyID: "Fantasy",
        LibraryChannelCatalog.seriesID: "Series",
        LibraryChannel.favoritesID: "Favorites"
    ]

    private static let logos: [String: Data] = {
        let assets = LibraryChannelCatalog.baseChannels.compactMap(\.sourceNumber) + Array(unnumberedLogoAssets.values)
        return Dictionary(uniqueKeysWithValues: assets.compactMap { asset in
            NSDataAsset(name: "OwnerChannelLogo" + asset).map { (asset, $0.data) }
        })
    }()

    static func logoData(for channel: LibraryChannel) -> Data? {
        channel.logoData ?? bundledLogo(for: channel)
    }

    static func bundledLogo(for channel: LibraryChannel) -> Data? {
        guard channel.hasCustomLogo != true, channel.logoColor == nil else { return nil }
        if let asset = unnumberedLogoAssets[channel.id] { return logos[asset] }
        guard let number = logoPreset(for: channel)?.sourceNumber else { return nil }
        return logos[number]
    }

    static func removingOldLogoCache(from channel: LibraryChannel) -> LibraryChannel {
        guard let oldLogo = channel.logoData, let bundled = bundledLogo(for: channel),
              let preset = logoPreset(for: channel), let number = preset.sourceNumber else { return channel }
        let serverLogo = channel.sourceImageTag != nil && channel.name == preset.name
        if !serverLogo, oldLogo != bundled {
            let hash = SHA256.hash(data: oldLogo).map { String(format: "%02x", $0) }.joined()
            guard hash == previousLogoHashes[number] else { return channel }
        }
        var updated = channel
        updated.logoData = nil
        return updated
    }

    private static func logoPreset(for channel: LibraryChannel) -> LibraryChannel? {
        guard let number = channel.sourceNumber,
              let preset = LibraryChannelCatalog.baseChannels.first(where: { $0.sourceNumber == number }) else { return nil }
        if channel.id == preset.id, channel.symbol == preset.symbol { return preset }
        if let sourceID = channel.sourceChannelID, channel.id == "guide." + sourceID, channel.symbol == "tv",
           LibraryChannelCatalog.ownerChannels.contains(where: { $0.id == preset.id }) {
            return preset
        }
        return nil
    }

    // Older builds stored copies in each profile. Identify those bytes without treating other uploaded art as a cache.
    private static let previousLogoHashes: [String: String] = [:]

    static func load(store: LibraryChannelStore, service: any JellyfinLiveTvServiceProtocol) async throws {
        let user = store.profile.userID
        var channels: [JellyfinChannel] = []
        var offset = 0
        repeat {
            try Task.checkCancellation()
            let page = try await service.getChannels(userID: user, startIndex: offset, limit: 100, filter: .any)
            let known = Set(channels.map(\.id))
            guard page.items.contains(where: { !known.contains($0.id) }) else { break }
            channels.append(contentsOf: page.items)
            offset += page.pageCount
            if offset >= (page.totalRecordCount ?? Int.max) || page.pageCount < 100 { break }
        } while true

        let originals = LibraryChannelCatalog.ownerChannels.compactMap { base in
            channels.first { $0.channelNumber == base.sourceNumber && $0.name == base.name }
        }
        try Task.checkCancellation()
        store.attachOriginalLogos(from: originals)
        guard !store.hasSharedETV else { return }
        // Try the active guide when the archived programme is unavailable.
        guard let episodeChannelNumber,
              let source = originals.first(where: { $0.channelNumber == episodeChannelNumber }),
              !store.channels.contains(where: { $0.sourceNumber == episodeChannelNumber || $0.sourceChannelID == source.id })
        else { return }
        let now = Date()
        let programs = try await service.getPrograms(channelIDs: [source.id], userID: user,
                                                      start: now, end: now.addingTimeInterval(7 * 86400))
        try Task.checkCancellation()
        let presets = makePresets(originals: [source], programs: programs, items: store.libraryItems,
                                  existing: store.channels)
        store.addPresets(presets.filter {
            if case let .lineup(ids) = $0.source { return !ids.isEmpty }
            return false
        })
    }

    static func makePresets(originals: [JellyfinChannel], programs: [JellyfinProgram],
                            items: [JellyfinItem], existing: [LibraryChannel]) -> [LibraryChannel] {
        let index = LibraryIndex(items: items)
        // Count different channels carrying a film, independently of repeats in any one guide.
        var usage: [String: Int] = [:]
        for channel in existing where channel.sourceChannelID != nil {
            if case let .lineup(ids) = channel.source {
                for id in Set(ids) { usage[id, default: 0] += 1 }
            }
        }
        let byChannel = Dictionary(grouping: programs, by: \.channelId)
        var presets: [LibraryChannel] = []
        for original in originals {
            let entries = (byChannel[original.id] ?? []).compactMap { program -> (Date, JellyfinItem)? in
                guard let date = program.startDate, let video = index.match(program) else { return nil }
                return (date, video)
            }.sorted { $0.0 < $1.0 }
            let retained = entries.filter { _, item in item.type != .movie || usage[item.id, default: 0] < 2 }
            for id in Set(retained.filter { $0.1.type == .movie }.map { $0.1.id }) {
                usage[id, default: 0] += 1
            }
            presets.append(.init(id: "guide." + original.id, name: original.name, symbol: "tv",
                                 source: .lineup(retained.map { $0.1.id }), order: .guideOrder,
                                 sourceChannelID: original.id, sourceImageTag: original.primaryImageTag,
                                 sourceNumber: original.channelNumber, anchor: retained.first?.0))
        }

        // Editorial picks supplement the observed guide. The server supplies the actual profile
        // access, type and rating. Record provenance so the viewer can revise the selection.
        let filmsByName = Dictionary(grouping: items.filter { $0.type == .movie }, by: \.name)
        for i in presets.indices {
            guard let number = presets[i].sourceNumber, let titles = recommendations[number],
                  case let .lineup(ids) = presets[i].source else { continue }
            let present = Set(ids)
            var additions: [String] = []
            for title in titles {
                guard let matches = filmsByName[title], matches.count == 1, let film = matches.first,
                      (film.communityRating ?? 0) > 6,
                      !present.contains(film.id), usage[film.id, default: 0] < 2 else { continue }
                usage[film.id, default: 0] += 1
                additions.append(film.id)
            }
            presets[i].source = .lineup(ids + additions)
            presets[i].suggestedItemIDs = Set(additions)
        }
        return presets
    }

    static let recommendations: [String: [String]] = [:]

    /// Keep a small copy with the definition so the original mark survives tuner removal.
    /// Copy only while the profile and source image are still the ones that requested it.
    static func preserveLogos(store: LibraryChannelStore, images: JellyfinImageService) async {
        for channel in store.channels {
            guard !Task.isCancelled else { return }
            guard channel.hasCustomLogo != true, logoData(for: channel) == nil,
                  let id = channel.sourceChannelID, let tag = channel.sourceImageTag,
                  let url = images.imageURL(itemID: id, serverID: store.profile.serverID, tag: tag,
                                            maxWidth: 128, maxHeight: 128) else { continue }
            let request = URLRequest(url: url, timeoutInterval: 8)
            guard case let .whole(bytes) = await ImageFetch.load(request), !Task.isCancelled,
                  let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let data = try? PersonalChannelLogo.thumbnail(source),
                  var current = store.channels.first(where: { $0.id == channel.id }),
                  current.sourceImageTag == tag, current.logoData == nil else { continue }
            current.logoData = data
            store.save(current)
        }
    }

    /// Year disambiguates film remakes. Series title, season and episode identify a chapter even
    /// when XMLTV supplies a placeholder episode title. Ambiguous matches are left out.
    struct LibraryIndex {
        private var movies: [String: [JellyfinItem]] = [:]
        private var episodes: [String: [JellyfinItem]] = [:]

        init(items: [JellyfinItem]) {
            for item in items {
                switch item.type {
                case .movie:
                    let names = Set([item.name, item.originalTitle].compactMap { $0 }.map(Self.key))
                    for name in names { movies[name, default: []].append(item) }
                case .episode:
                    if let series = item.seriesName, let season = item.parentIndexNumber, let number = item.indexNumber {
                        episodes[Self.episodeKey(series, season, number), default: []].append(item)
                    }
                default: break
                }
            }
        }

        func match(_ program: JellyfinProgram) -> JellyfinItem? {
            if program.isSeries == true, let season = program.parentIndexNumber, let number = program.indexNumber {
                return matchEpisode(series: [program.seriesName ?? program.name], season: season, episode: number,
                                    titles: program.episodeTitle.map { [$0] } ?? [])
            }
            guard program.isMovie == true else { return nil }
            return matchMovie(titles: [program.name], year: program.productionYear)
        }

        func matchMovie(titles: [String], year: Int?) -> JellyfinItem? {
            let candidates = Set(titles.flatMap { movies[Self.key($0)] ?? [] }).filter {
                year == nil || $0.productionYear == year
            }
            return candidates.count == 1 ? candidates.first : nil
        }

        func matchEpisode(series: [String], season: Int, episode: Int, titles: [String]) -> JellyfinItem? {
            let candidates = Set(series.flatMap { episodes[Self.episodeKey($0, season, episode)] ?? [] })
            let names = Set(titles.map(Self.key).filter { !$0.isEmpty })
            if candidates.count > 1, !names.isEmpty {
                let named = candidates.filter {
                    names.contains(Self.key($0.name)) || $0.originalTitle.map { names.contains(Self.key($0)) } == true
                }
                return named.count == 1 ? named.first : nil
            }
            return candidates.count == 1 ? candidates.first : nil
        }

        private static func key(_ name: String) -> String {
            name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                .replacingOccurrences(of: "ё", with: "е")
        }

        private static func episodeKey(_ series: String, _ season: Int, _ number: Int) -> String {
            "\(key(series))|\(season)|\(number)"
        }
    }
}
