import SwiftUI

/// Person-page navigation target. Jellyfin cast carries no TMDB id, and resolving one costs a round
/// trip, so the route is pushed with `tmdbID` nil and PersonDetailView resolves it behind its own
/// loading state. Resolving before the push meant a tap with no feedback at all, for as long as the
/// server took, and permanent silence when the person had no TMDB id (Sodalite#55).
struct PersonRoute: Identifiable, Hashable {
    let tmdbID: Int?
    let jellyfinPersonID: String?
    let name: String
    /// TMDB id of the title the tap came from. Not part of the identity, it only helps the person
    /// page tell two same-named TMDB people apart when it has to resolve by name (Sodalite#143).
    let sourceTMDBID: Int?
    var id: String { jellyfinPersonID ?? tmdbID.map(String.init) ?? name }

    init(tmdbID: Int? = nil, jellyfinPersonID: String? = nil, name: String, sourceTMDBID: Int? = nil) {
        self.tmdbID = tmdbID
        self.jellyfinPersonID = jellyfinPersonID
        self.name = name
        self.sourceTMDBID = sourceTMDBID
    }

    /// Route for a cast-row tap, keeping whichever id the source knows.
    init(member: CastMember, sourceTMDBID: Int? = nil) {
        self.init(
            tmdbID: member.personID,
            jellyfinPersonID: member.jellyfinPersonID,
            name: member.name,
            sourceTMDBID: sourceTMDBID
        )
    }
}

/// Map Jellyfin credits to one card per confirmed person. Give the same route to all of their credits.
/// `imageWidth` comes from the caller's LayoutMetrics tier so the requested pixels track the rendered circle.
func jellyfinCastMembers(
    from people: [PersonInfo],
    imageService: JellyfinImageService,
    imageWidth: Int,
    serverID: String? = nil,
    directory: PersonDirectory? = nil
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
        let photo = aliases.first { $0.imageTag != nil }
        let names = (preferred?.names ?? []) + aliases.flatMap(\.names) + [person.name]
        return CastMember(
            id: preferred?.id ?? person.id,
            name: PersonName.display(names),
            role: person.role,
            imageURL: imageService.personImageURL(
                personID: person.primaryImageTag == nil ? (photo?.id ?? person.id) : person.id,
                tag: person.primaryImageTag ?? photo?.imageTag,
                maxWidth: imageWidth,
                serverID: serverID
            ),
            personID: aliases.lazy.compactMap { $0.identity.tmdbID }.first,
            jellyfinPersonID: preferred?.id ?? person.id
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
        #if os(iOS)
        content.onScrollVisibilityChange(threshold: 0.1) { inViewport = $0 }
            .task(id: inViewport ? scope : nil) {
                if inViewport { await load(scope) }
            }
        #else
        content.task(id: scope) { await load(scope) }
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
/// (Sodalite#50 follow-up). Wrapping also survives the next button, a scroller only hides it.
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

/// The metadata line of the detail glass panels, with the tagline set against it on the trailing
/// edge (Sodalite#15 round 6 follow-up). Baseline-aligned so the two sit level rather than drifting
/// as independent stacks; the left cell takes layout priority and never truncates, the tagline gets
/// what is left and truncates first. While detail is in flight the right cell reserves the line so
/// the panel does not grow when the tagline lands.
///
/// Genres and studios used to sit here too, on a second row (Sodalite#146 round 2). With the
/// synopsis in the panel since round 1 they were the fourth and fifth block of text in one card,
/// and neither is what a viewer scans a detail page for. Both moved into More Details, which also
/// gave the reader on a SERIES root something to say: a series carries no media streams, so until
/// then the reader was the synopsis over again. Director and writer were never here, they are in the
/// cast row.
struct DetailInfoRows<LeftPrimary: View>: View {
    let item: JellyfinItem
    let hasFullDetail: Bool
    @ViewBuilder let leftPrimary: () -> LeftPrimary

    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.dependencies) private var dependencies

    /// Whether there is anything for the trailing cell to show.
    static func hasContent(_ item: JellyfinItem) -> Bool {
        !(item.taglines?.first?.isEmpty ?? true)
    }

    var body: some View {
        let wantsTagline = dependencies.appearancePreferences.showTagline
        let tagline = wantsTagline ? item.taglines?.first : nil
        let hasTagline = !(tagline?.isEmpty ?? true)
        // Reserved only while the trailing cell can still gain content: once the detail fetch
        // settles empty, or the viewer switched taglines off, the row collapses to its left cell.
        let showPlaceholder = wantsTagline && !hasFullDetail && !Self.hasContent(item)

        if hSizeClass == .compact {
            // Phone: the metadata alone, in a no-wrap horizontal scroll, so values never break
            // mid-token ("2 Std. 32 Min.") or stack vertically in the tight panel. The tagline has
            // never been drawn at this width and still is not: the column is one narrow card.
            leftPrimary()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        } else {
            HStack(alignment: .firstTextBaseline) {
                leftPrimary()
                    .layoutPriority(1)
                Spacer(minLength: 24)
                if hasTagline, let tagline {
                    Text(tagline)
                        .font(.callout)
                        .italic()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if showPlaceholder {
                    placeholder
                }
            }
        }
    }

    /// Reserved, not a skeleton, and the same answer the synopsis under it has given since round 1.
    /// This used to be an opaque `surface` bar, which on a title with no tagline at all appeared at
    /// the snapshot deadline and vanished when the fetch landed: a grey block that never became
    /// anything, over a material it could not match (Sodalite#146 round 4, reported on a device).
    /// Set in the tagline's own font so what it holds open is the line that may arrive.
    private var placeholder: some View {
        Text(verbatim: " ")
            .font(.callout)
            .italic()
            .lineLimit(1)
    }
}
