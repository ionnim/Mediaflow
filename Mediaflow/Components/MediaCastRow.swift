import SwiftUI

/// Source-neutral cast member so Jellyfin and Seerr detail views share one row. `personID` is the TMDB id used for filmography navigation; nil disables the tap.
struct CastMember: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let role: String?
    let imageURL: URL?
    let personID: Int?
    /// Jellyfin person id (resolved to TMDB on tap); nil for Seerr-sourced cast, which set `personID` directly.
    let jellyfinPersonID: String?
    var nameLookup: NameLookup? = nil
    /// A provided or resolved spelling, separate from the fallback used for matching a route.
    var confirmedName: String? = nil
    var portrait: PersonPortrait? = nil

    func selected(with resolvedName: String?) -> Self {
        var selection = self
        selection.confirmedName = resolvedName ?? confirmedName
        return selection
    }

    /// Evidence for the portrait label only. Navigation and credit merging keep
    /// the IDs and name supplied by the existing cast mapping.
    struct NameLookup: Hashable, Sendable {
        let people: [LibraryPerson]
        let catalogID: Int?
        let profile: ProfileRef?

        init?(names: [String], people: [LibraryPerson], catalogID: Int? = nil,
              profile: ProfileRef? = nil, russian: Bool = PersonName.usesRussian) {
            guard russian, !names.contains(where: PersonName.isRussian) else { return nil }
            let identified = people.filter { !$0.identity.keys.isEmpty }
            guard !identified.isEmpty || catalogID != nil else { return nil }
            self.people = identified
            self.catalogID = catalogID
            self.profile = profile
        }

        @MainActor
        func resolve(spotlightName: ((LibraryPerson) async -> String?)? = nil) async -> String? {
            let catalog = catalogID.map { PersonProviderIDs(tmdbID: $0) }
            return await PersonRussianNames.preferred(people: people, catalog: catalog, spotlightName: spotlightName)
        }
    }
}

extension CastMember {
    /// The same person's next credit folded into this one: the jobs join, the first entry keeps the
    /// rest, and a portrait that hangs on the later credit is picked up rather than dropped.
    func mergingCredit(_ other: CastMember) -> CastMember {
        var jobs: [String] = []
        for job in [role, other.role] {
            let trimmed = job?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty,
                  !jobs.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame })
            else { continue }
            jobs.append(trimmed)
        }
        return CastMember(
            id: id,
            name: name,
            role: jobs.isEmpty ? nil : jobs.joined(separator: ", "),
            imageURL: imageURL ?? other.imageURL,
            personID: personID ?? other.personID,
            jellyfinPersonID: jellyfinPersonID ?? other.jellyfinPersonID,
            nameLookup: nameLookup,
            confirmedName: confirmedName,
            portrait: imageURL == nil ? other.portrait : portrait
        )
    }
}

extension Array where Element == CastMember {
    /// One card per person. The row identifies its cards by person id, and a repeated id makes
    /// SwiftUI's ForEach "give undefined results", measured on tvOS 26 as a slot that holds its
    /// space and draws nothing (Big Buck Bunny, whose writer also directed it, so Jellyfin sends
    /// him twice under one id). Other update paths break differently: the row keeping the previous
    /// item's cast, or staying empty. TMDB does the same for an actor credited with two characters.
    ///
    /// Caps, filters and the server's order stay the caller's business, so this only folds the
    /// repeats into the place their first credit already holds.
    func mergingDuplicatePeople() -> [CastMember] {
        var merged: [CastMember] = []
        var positionByID: [String: Int] = [:]
        for member in self {
            if let position = positionByID[member.id] {
                merged[position] = merged[position].mergingCredit(member)
            } else {
                positionByID[member.id] = merged.count
                merged.append(member)
            }
        }
        return merged
    }
}

/// Horizontal strip of cast portraits; `onSelect` nil makes the cards non-interactive.
struct MediaCastRow: View {
    /// nil suppresses the built-in heading, for callers that draw their own section header.
    var title: LocalizedStringKey? = "detail.cast"
    let members: [CastMember]
    /// Overrides the tier's row inset so the row can line up with a host screen that insets differently.
    var inset: CGFloat? = nil
    /// tvOS: which card holds focus, so a host can aim the row's first entry at its first card
    /// (upstream #146 round 2). Left nil the row behaves exactly as it did, which is what every
    /// caller outside the detail pages wants.
    var focusedID: FocusState<String?>.Binding? = nil
    var subtitle: LocalizedStringKey? = nil
    var onSelect: ((CastMember) -> Void)? = nil

    @Environment(\.horizontalSizeClass) private var hSizeClass
    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }
    private var rowInset: CGFloat { inset ?? metrics.rowInset }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                MediaRowHeading(title: Text(title), subtitle: subtitle)
                    .padding(.horizontal, rowInset)
            }

            // The focused card grows around its centre and the scroll view clips whatever leaves
            // its bounds. A 276pt tvOS card overshoots 6.9pt per side at 1.05, so the tier's row
            // padding has to carry it; the flat 12pt here cut the ring off the top of the enlarged
            // portrait (upstream #55 device round).
            RowScrollView(leading: rowInset, trailing: rowInset,
                          vertical: metrics.rowVerticalPadding) {
                // Top-aligned: a two-line role (or a member with no role at all) makes cards
                // differ in height, and centering would push their portraits out of line.
                LazyHStack(alignment: .top, spacing: metrics.itemSpacing) {
                    ForEach(members.mergingDuplicatePeople()) { member in
                        bindingFocus(
                            MediaCastCard(
                                member: member,
                                portrait: metrics.castPortrait,
                                labelWidth: metrics.castLabelWidth,
                                onSelect: onSelect
                            ),
                            to: member.id
                        )
                    }
                }
            }
            .focusSectionCompat()
        }
    }

    /// The binding is optional, so the branch is on the ROW and identical for every card in it; a
    /// ForEach whose rows take different branches hands the focus engine two view shapes in one
    /// list, which is the trap `CollectionDetailView` already works around.
    @ViewBuilder
    private func bindingFocus(_ card: some View, to id: String) -> some View {
        if let focusedID {
            card.focused(focusedID, equals: id)
        } else {
            card
        }
    }
}

struct MediaCastCard: View {
    let member: CastMember
    let portrait: CGFloat
    let labelWidth: CGFloat
    var onSelect: ((CastMember) -> Void)? = nil
    @FocusState private var isFocused: Bool
    @Environment(\.dependencies) private var dependencies
    @State private var resolvedName: (lookup: CastMember.NameLookup, name: String?)?
    #if os(tvOS)
    @State private var focusAcquiredAt: Date?
    #endif

    var body: some View {
        let lookup = member.nameLookup
        interactiveCard.task(id: lookup) {
            if let lookup { await loadName(for: lookup) }
        }
    }

    @ViewBuilder private var interactiveCard: some View {
        if let onSelect {
            #if os(tvOS)
            // A short Select can miss the long-press gesture on a row with parent focus.
            Button {
                guard let focusAcquiredAt,
                      Date().timeIntervalSince(focusAcquiredAt) >= StableTapModifier.stableFocusWindow
                else { return }
                onSelect(member.selected(with: currentSpelling))
            } label: {
                artwork(isFocused: focusAcquiredAt != nil)
            }
            .buttonStyle(CastButtonStyle(focusAcquiredAt: $focusAcquiredAt))
            #else
            card
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { onSelect(member.selected(with: currentSpelling)) }
            #endif
        } else {
            card
        }
    }

    private var card: some View {
        artwork(isFocused: isFocused)
            .focusableSurface()
            .focused($isFocused)
            .stableTap(isFocused: isFocused) { onSelect?(member.selected(with: currentSpelling)) }
    }

    private func artwork(isFocused: Bool) -> some View {
        VStack(spacing: 8) {
            AsyncCachedImage(url: member.imageURL) { image in
                image
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } placeholder: {
                ZStack {
                    Circle().fill(.ultraThinMaterial)
                    Text(displayName.profileInitials)
                        .font(.title3)
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: portrait, height: portrait)
            .clipShape(Circle())
            // Bounded for the same reason as MediaCard's poster: a fill-scaled image overflows its
            // frame, and the clip above is visual only, so the invisible part stays tappable and
            // covers the neighbour drawn before it (discussion #98).
            .contentShape(Circle())
            .overlay(
                MediaFocusRing(
                    shape: Circle(),
                    isFocused: isFocused
                )
            )
            .accessibilityHidden(true)

            VStack(spacing: 2) {
                // Four of the 24 measured cast names still overrun the tvOS label at 25pt;
                // shrinking those beats an ellipsis after seven characters.
                Text(displayName)
                    .font(.caption)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .redacted(reason: isResolvingSpelling ? .placeholder : [])
                if let role = member.role, !role.isEmpty {
                    Text(role)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(width: labelWidth)
        }
        .accessibilityElement(children: .combine)
        // Own shadow: a 180pt circular portrait does not carry a rectangular card's r20/y10 throw.
        .focusResponse(.card.withShadow(opacity: 0.3, radius: 10, y: 5), isFocused: isFocused)
    }

    private var currentSpelling: String? {
        guard let resolvedName, resolvedName.lookup == member.nameLookup else { return member.confirmedName }
        return resolvedName.name ?? member.confirmedName
    }

    private var displayName: String { currentSpelling ?? member.name }

    private var isResolvingSpelling: Bool {
        guard let lookup = member.nameLookup else { return false }
        return resolvedName?.lookup != lookup
    }

    private func loadName(for lookup: CastMember.NameLookup) async {
        var spotlightName: ((LibraryPerson) async -> String?)?
        #if !os(tvOS)
        if let profile = lookup.profile {
            spotlightName = { [spotlight = dependencies.spotlight] person in
                await spotlight.russianName(for: person, profile: profile)
            }
        }
        #endif
        let name = await lookup.resolve(spotlightName: spotlightName)
        guard !Task.isCancelled else { return }
        resolvedName = (lookup, name)
    }
}

#if os(tvOS)
/// Read the button's focus without competing with the row's focused member ID.
private struct CastButtonStyle: ButtonStyle {
    @Environment(\.isFocused) private var isFocused
    @Binding var focusAcquiredAt: Date?

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: isFocused, initial: true) { _, focused in
                focusAcquiredAt = focused ? Date() : nil
            }
    }
}
#endif
