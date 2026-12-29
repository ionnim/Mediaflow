import SwiftUI

/// Person-page navigation target. Jellyfin cast carries no TMDB id, and resolving one costs a round
/// trip, so the route is pushed with `tmdbID` nil and PersonDetailView resolves it behind its own
/// loading state. Resolving before the push meant a tap with no feedback at all, for as long as the
/// server took, and permanent silence when the person had no TMDB id (upstream #55).
struct PersonRoute: Identifiable, Hashable {
    let tmdbID: Int?
    let jellyfinPersonID: String?
    let name: String
    let confirmedName: String?
    let portrait: PersonPortrait?
    let portraitPreviewURL: URL?
    /// TMDB id of the title the tap came from. Not part of the identity, it only helps the person
    /// page tell two same-named TMDB people apart when it has to resolve by name (upstream #143).
    let sourceTMDBID: Int?
    var id: String { jellyfinPersonID ?? tmdbID.map(String.init) ?? name }

    init(tmdbID: Int? = nil, jellyfinPersonID: String? = nil, name: String, confirmedName: String? = nil,
         sourceTMDBID: Int? = nil, portrait: PersonPortrait? = nil, portraitPreviewURL: URL? = nil) {
        self.tmdbID = tmdbID
        self.jellyfinPersonID = jellyfinPersonID
        self.name = name
        self.confirmedName = confirmedName
        self.sourceTMDBID = sourceTMDBID
        self.portrait = portrait
        self.portraitPreviewURL = portraitPreviewURL
    }

    /// Route for a cast-row tap, keeping whichever id the source knows.
    init(member: CastMember, sourceTMDBID: Int? = nil) {
        self.init(
            tmdbID: member.personID,
            jellyfinPersonID: member.jellyfinPersonID,
            name: member.name,
            confirmedName: member.confirmedName,
            sourceTMDBID: sourceTMDBID,
            portrait: member.portrait,
            portraitPreviewURL: member.imageURL
        )
    }
}

extension PersonPortrait {
    func imageURL(jellyfin: JellyfinImageService, serverID: String? = nil, maxWidth: Int,
                  seerr: SeerrImageURL = .unavailable, profileSize: SeerrImageURL.ProfileSize? = nil) -> URL? {
        switch self {
        case .jellyfin(let id, let tag):
            return jellyfin.personImageURL(personID: id, tag: tag, maxWidth: maxWidth, serverID: serverID)
        case .tmdb(let path):
            return seerr.profile(path: path, size: profileSize ?? .covering(maxWidth))
        }
    }
}

/// Map Jellyfin credits to one card per confirmed person. Give the same route to all of their credits.
/// `imageWidth` comes from the caller's LayoutMetrics tier so the requested pixels track the rendered circle.
func jellyfinCastMembers(
    from people: [PersonInfo],
    imageService: JellyfinImageService,
    imageWidth: Int,
    serverID: String? = nil,
    directory: PersonDirectory? = nil,
    profile: ProfileRef? = nil
) -> [CastMember] {
    let cards = people.prefix(30).map { person in
        let aliases: [LibraryPerson]
        if let directory, let seed = directory.byID[person.id] {
            let candidates = directory.candidates(ids: seed.identity, names: seed.names)
            aliases = PersonLibrary.aliases(of: seed, in: candidates, catalogID: seed.identity,
                                            names: seed.originalName.map { [$0] } ?? [])
        } else {
            aliases = []
        }
        let preferred = PersonLibrary.preferred(aliases)
        let portrait = PersonPortrait(jellyfinID: person.id, tag: person.primaryImageTag)
            ?? aliases.lazy.compactMap(\.portrait).first
        let names = (preferred?.names ?? []) + aliases.flatMap(\.names) + [person.name]
        return CastMember(
            id: preferred?.id ?? person.id,
            name: PersonName.display(names),
            role: person.role,
            imageURL: portrait?.imageURL(jellyfin: imageService, serverID: serverID, maxWidth: imageWidth),
            personID: PersonLibrary.unambiguousTMDBID(aliases),
            jellyfinPersonID: preferred?.id ?? person.id,
            nameLookup: CastMember.NameLookup(names: names, people: aliases, profile: profile),
            confirmedName: PersonName.usesRussian ? PersonName.russianSpelling(in: names) : nil,
            portrait: portrait
        )
    }
    return Array(cards.mergingDuplicatePeople().prefix(15))
}

extension View {
    func readsPersonDirectory(session: ServerSession, userID: String?,
                              update: @escaping (PersonDirectory?) -> Void) -> some View {
        modifier(PersonDirectoryReader(session: session, userID: userID, update: update))
    }
}

private struct PersonDirectoryReader: ViewModifier {
    let session: ServerSession
    let userID: String?
    let update: (PersonDirectory?) -> Void
    @State private var inViewport = false

    func body(content: Content) -> some View {
        let scope = session.server.flatMap { server in userID.map { CacheIdentity(serverID: server.id, userID: $0) } }
        let scopedContent = content.onChange(of: scope) { _, _ in update(nil) }
        #if os(iOS)
        scopedContent.onScrollVisibilityChange(threshold: 0.1) { inViewport = $0 }
            .task(id: inViewport ? scope : nil) {
                if inViewport { await load(scope) }
            }
        #else
        scopedContent.task(id: scope) { await load(scope) }
        #endif
    }

    private func load(_ scope: CacheIdentity?) async {
        guard let scope else { return }
        let service = session.itemService
        let cached = await service.peopleDirectory(userID: scope.userID, serverID: scope.serverID, refresh: false)
        guard !Task.isCancelled else { return }
        update(cached)
        if cached?.isFresh != true,
           let directory = await service.peopleDirectory(userID: scope.userID, serverID: scope.serverID, refresh: true),
           !Task.isCancelled {
            update(directory)
        }
    }
}

/// The detail pages' action row: one line on regular widths (tvOS, iPad), wrapping lines on compact
/// ones. Deliberately not a horizontal scroll any more: an action past the right edge is an action
/// nobody finds, which is exactly how the per-series spoiler button went unnoticed on the iPhone
/// (upstream #50 follow-up). Wrapping also survives the next button, a scroller only hides it.
struct DetailActionRow<Content: View>: View {
    var alignment: FlowAlignment = .leading
    var spacing: CGFloat = 16
    /// Even split across the rows the wrap needs, so six buttons read as 3+3 rather than 5+1.
    var balanced: Bool = false
    @ViewBuilder let content: () -> Content

    @Environment(\.horizontalSizeClass) private var hSizeClass

    /// Every iOS width wraps, not just compact: a Pro Max in landscape reports a REGULAR width, and
    /// there an unwrapped HStack of a long resume label plus ten secondaries outgrew the screen,
    /// widened the whole page and clipped it on both sides. FlowLayout keeps one line while it fits.
    private var wraps: Bool {
        #if os(iOS)
        true
        #else
        hSizeClass == .compact
        #endif
    }

    var body: some View {
        Group {
            if wraps {
                FlowLayout(alignment: alignment, spacing: spacing, balanced: balanced) {
                    content()
                }
            } else {
                HStack(spacing: spacing) {
                    content()
                }
            }
        }
        .collapsesActionButtonLabel()
    }
}
