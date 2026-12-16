import Foundation

/// Picks the artwork item for each Genres tile. Each tile probes a few random items of its genre;
/// a candidate counts only if it really carries that genre, because a server that merely emulates
/// Jellyfin can ignore `Genres=` (and the random sort) and hand every tile the same first item
/// (Discord, 2026-10-25). Among the real matches a tile prefers one no earlier tile has taken, so
/// a small library does not paint the same poster across the row either.
enum GenreTilePick {
    static let candidateCount = 6

    /// Store the image identity; build its authenticated URL from the active session when it is drawn.
    nonisolated struct Artwork: Codable, Equatable, Sendable {
        let itemID: String
        let imageType: ImageType
        let tag: String
        var fallbackBackdropTag: String? = nil
    }

    static func fields(_ fields: String) -> String {
        let names = fields.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if names.contains(where: { $0.caseInsensitiveCompare("Genres") == .orderedSame }) { return fields }
        return fields.isEmpty ? "Genres" : fields + ",Genres"
    }

    /// One artwork item per tag, in tag order. A tag whose probe came back empty is absent (the
    /// genre has no movies or series); a tag whose probe found items but none carrying the genre maps
    /// to nil, so the tile stays and shows its name on the plain surface.
    static func pick(tags: [JellyfinGenre], candidates: [String: [JellyfinItem]]) -> [String: JellyfinItem?] {
        var used = Set<String>()
        var picks: [String: JellyfinItem?] = [:]
        for tag in tags {
            guard let probe = candidates[tag.id], !probe.isEmpty else { continue }
            let matching = matchingItems(for: tag, in: probe)
            let item = matching.first { !used.contains($0.id) } ?? matching.first
            if let item { used.insert(item.id) }
            picks[tag.id] = .some(item)
        }
        return picks
    }

    /// Keep the rating order within each image type. Backdrops can fill a free slot, and a
    /// title that has both images only appears once.
    static func searchArtwork(for genre: JellyfinGenre, primaryItems: [JellyfinItem],
                              backdropItems: [JellyfinItem] = []) -> [Artwork] {
        let matches = artwork(for: genre, in: primaryItems, imageType: .primary)
            + artwork(for: genre, in: backdropItems, imageType: .backdrop)
        let liveAction = matches.filter { !$0.animated }
        let prefersAnimation = genre.isAnime || GenreFilter.isAnimation(genre.name)
        let preferred: [(artwork: Artwork, animated: Bool)]
        if prefersAnimation || liveAction.isEmpty {
            preferred = matches
        } else if GenreFilter.isAction(genre.name) {
            preferred = liveAction
        } else {
            preferred = liveAction + matches.filter(\.animated)
        }
        var seen = Set<String>()
        var posters: [Artwork] = []
        for candidate in preferred where seen.insert(candidate.artwork.itemID).inserted {
            posters.append(candidate.artwork)
            if posters.count == 2 { break }
        }
        return posters
    }

    private static func artwork(for genre: JellyfinGenre, in items: [JellyfinItem],
                                imageType: ImageType) -> [(artwork: Artwork, animated: Bool)] {
        matchingItems(for: genre, in: items).compactMap { item in
            guard !item.isVirtual, item.type == .movie || item.type == .series else { return nil }
            let backdropTag: String? = item.backdropImageTags?.first.flatMap { $0.isEmpty ? nil : $0 }
            let tag = imageType == .primary ? item.imageTags?.primary : backdropTag
            guard let tag, !tag.isEmpty else { return nil }
            let animated = item.genres?.contains { GenreFilter.isAnimation($0) || GenreFilter.TaggedGenre.anime.matches($0) } == true
                || GenreFilter.hasAnimeTag(item.tags)
            return (Artwork(itemID: item.id, imageType: imageType, tag: tag,
                            fallbackBackdropTag: imageType == .primary ? backdropTag : nil), animated)
        }
    }

    private static func matchingItems(for genre: JellyfinGenre, in items: [JellyfinItem]) -> [JellyfinItem] {
        if let taggedGenre = genre.taggedGenre {
            return items.filter {
                $0.genres?.contains(where: taggedGenre.matches) == true || taggedGenre.hasTag(in: $0.tags)
            }
        }
        let names = Set(genre.sourceNames.map { $0.lowercased() })
        return items.filter { $0.genres?.contains { names.contains($0.lowercased()) } == true }
    }
}
