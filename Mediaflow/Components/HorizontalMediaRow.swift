import SwiftUI

/// Keep the remote's current card in its visible slot until focus leaves this
/// shelf. The model stays in server order and the card still gets fresh data.
struct PlaybackRowFocus: Equatable {
    let origin: String
    let index: Int

    func pin(in items: [JellyfinItem]) -> [JellyfinItem] {
        guard let source = items.firstIndex(where: { $0.originKey == origin }),
              source != index else { return items }
        var result = items
        let current = result.remove(at: source)
        result.insert(current, at: min(index, result.endIndex))
        return result
    }

    func replacement(in keys: [String]) -> String? {
        guard !keys.isEmpty, !keys.contains(origin) else { return nil }
        return keys[min(index, keys.count - 1)]
    }
}

struct HorizontalMediaRow: View {
    struct EpisodeTransfer {
        let namespace: Namespace.ID
        let origins: Set<String>
        var target: String?
    }

    let title: LocalizedStringKey
    /// Rendered verbatim instead of `title` for per-library rows whose heading is a runtime string, not a localization key.
    var verbatimTitle: String? = nil
    let items: [JellyfinItem]
    let imageURLProvider: (JellyfinItem) -> URL?
    /// Per-item fallback image tried when the primary fails (e.g. series Thumb to backdrop/still).
    var fallbackURLProvider: ((JellyfinItem) -> URL?)? = nil
    var onItemSelected: ((JellyfinItem) -> Void)?
    var cardStyle: MediaCardStyle = .poster
    /// upstream #66. The row paints show-level art rather than each item's own still, so the cards
    /// skip the spoiler blur (Continue Watching set to Backdrop or Thumb).
    var showsSeriesArtwork: Bool = false
    /// Per-card server chip (upstream #85).
    var itemLabel: ((JellyfinItem) -> String?)? = nil
    /// Set on a capped row: a trailing card that opens the full list.
    var onShowAll: (() -> Void)? = nil
    /// Overrides the tier's row inset so the row can line up with a host screen that insets differently.
    var inset: CGFloat? = nil
    var presentation: MediaCardPresentation = .standard
    var subtitle: LocalizedStringKey? = nil
    var onOpenSection: (() -> Void)? = nil
    var onMergeNextUp: (() -> Void)? = nil
    var episodeTransfer: EpisodeTransfer? = nil
    var showsResumeControls = false
    var keepsPlaybackFocus = false
    var showsContentLogos = false
    var sectionDestination: AnyView? = nil

    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }
    private var rowInset: CGFloat { inset ?? metrics.rowInset }
    /// With the sidebar beside the content (upstream #140) the rail and its gap ARE the left margin.
    /// `inset` overrides the tier but not the shell: a host screen that insets differently still
    /// has to start where every other row on the same TV starts.
    private var leadingInset: CGFloat {
        shellPaysLeading ? metrics.rowLeading(shellPaysLeading: true) : rowInset
    }
    private var verticalInset: CGFloat {
        #if os(tvOS)
        presentation == .standard ? metrics.rowVerticalPadding : 14
        #else
        presentation == .standard ? metrics.rowVerticalPadding : 2
        #endif
    }

    private var titleText: Text { verbatimTitle.map { Text(verbatim: $0) } ?? Text(title) }
    #if os(iOS) || os(tvOS)
    private var previewLimit: Int {
        // Keep the entire joined playback row reachable even when all of the next
        // episodes are older than the first ten unfinished titles.
        if showsResumeControls, episodeTransfer != nil { return items.count }
        return cardStyle == .landscape ? MobileBrowse.widePreviewLimit : MobileBrowse.posterPreviewLimit
    }
    #endif
    #if os(tvOS)
    @FocusState private var focusedPlaybackItem: String?
    @State private var anchor: PlaybackRowFocus?
    #endif
    private var previewItems: ArraySlice<JellyfinItem> {
        #if os(iOS)
        items.prefix(previewLimit)
        #elseif os(tvOS)
        let visible = anchor?.pin(in: items) ?? items
        return visible.prefix(previewLimit)
        #else
        items[...]
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: presentation == .standard ? 12 : 9) {
            HStack(alignment: .top, spacing: 12) {
                heading
                if let onMergeNextUp {
                    Spacer(minLength: 0)
                    MergeNextUpButton(merge: onMergeNextUp)
                }
            }
            .padding(.leading, leadingInset).padding(.trailing, rowInset)

            if showsResumeControls {
                ScrollViewReader { proxy in
                    cards
                        .onChange(of: episodeTransfer?.target) { _, origin in
                            guard let origin else { return }
                            #if os(tvOS)
                            focusedPlaybackItem = origin
                            #else
                            withAnimation(reduceTransferMotion ? nil : .smooth(duration: 0.5)) {
                                proxy.scrollTo(origin)
                            }
                            #endif
                        }
                }
            } else {
                cards
            }
        }
    }

    private var cards: some View {
        RowScrollView(leading: leadingInset, trailing: rowInset, vertical: verticalInset) {
            LazyHStack(spacing: metrics.itemSpacing) {
                // Per server: two servers can carry the same id, and a repeated identity draws a blank card.
                ForEach(previewItems, id: \.originKey) { item in
                    #if os(tvOS)
                    if keepsPlaybackFocus {
                        playbackCard(for: item).focused($focusedPlaybackItem, equals: item.originKey)
                    } else {
                        rowCard(for: item)
                    }
                    #else
                    playbackCard(for: item)
                    #endif
                }
                #if os(macOS)
                if let onShowAll, onOpenSection == nil {
                    FocusableCard(action: onShowAll, exposesButtonSemantics: true) { isFocused in
                        ShowAllCard(style: cardStyle, isFocused: isFocused)
                    }
                }
                #endif
            }
        }
        #if os(iOS)
        // The system lifts a held card inside the row before moving it into
        // the context menu. Let that first part grow past the row's bounds.
        .scrollClipDisabled()
        #else
        .scrollClipDisabled(episodeTransfer?.target != nil)
        #endif
        // A row is its own focus section so vertical navigation can reach it from any column (#80).
        .focusSectionCompat()
        #if os(tvOS)
        .onChange(of: focusedPlaybackItem) { _, origin in
            guard let origin, let index = previewItems.firstIndex(where: { $0.originKey == origin }) else {
                anchor = nil
                return
            }
            anchor = PlaybackRowFocus(origin: origin, index: index)
        }
        .onChange(of: keepsPlaybackFocus ? items.map(\.originKey) : []) { _, keys in
            // Never reclaim focus from another row, menu or an intervening move.
            guard let anchor, focusedPlaybackItem == anchor.origin,
                  let target = anchor.replacement(in: keys) else { return }
            focusedPlaybackItem = target
        }
        #endif
        .enrichesPosterBadges(presentation.showsOverlays && !showsResumeControls ? Array(previewItems) : [])
    }

    @Environment(\.accessibilityReduceMotion) private var reduceTransferMotion

    @ViewBuilder
    private func playbackCard(for item: JellyfinItem) -> some View {
        if let episodeTransfer, !reduceTransferMotion, episodeTransfer.origins.contains(item.originKey) {
            rowCard(for: item)
                .matchedGeometryEffect(id: item.originKey, in: episodeTransfer.namespace)
                .transition(.opacity)
        } else {
            rowCard(for: item)
        }
    }

    @ViewBuilder
    private var heading: some View {
        if let sectionDestination {
            sectionLink { sectionDestination }
        } else {
            defaultHeading
        }
    }

    @ViewBuilder
    private var defaultHeading: some View {
        #if os(iOS) || os(tvOS)
        if let action = onOpenSection ?? onShowAll {
            MediaRowHeading(title: titleText, subtitle: subtitle, action: action)
        } else if items.count > previewLimit {
            sectionLink {
                MobileJellyfinShelfPage(title: titleText, items: items, style: cardStyle, imageURL: imageURLProvider,
                                        fallbackURL: fallbackURLProvider, showsSeriesArtwork: showsSeriesArtwork)
                    .detailCoverPush(hidesTabBar: false)
            }
        } else {
            MediaRowHeading(title: titleText, subtitle: subtitle)
        }
        #else
        MediaRowHeading(title: titleText, subtitle: subtitle, action: onOpenSection)
        #endif
    }

    private func sectionLink<Destination: View>(@ViewBuilder destination: () -> Destination) -> some View {
        NavigationLink {
            destination()
        } label: {
            MediaRowHeading(title: titleText, subtitle: subtitle, showsChevron: true)
                #if os(tvOS)
                .padding(.trailing, 10)
                #endif
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        #if os(tvOS)
        .buttonStyle(SectionHeadingButtonStyle())
        #else
        .buttonStyle(.plain)
        #endif
    }

    @ViewBuilder
    private func rowCard(for item: JellyfinItem) -> some View {
        #if os(iOS) || os(tvOS)
        if showsResumeControls {
            HomeResumeCard(item: item, imageURL: imageURLProvider(item),
                           fallbackURL: fallbackURLProvider?(item), showsSeriesArtwork: showsSeriesArtwork,
                           showsContentLogo: showsContentLogos) {
                onItemSelected?($0)
            }
        } else {
            standardCard(for: item)
        }
        #else
        standardCard(for: item)
        #endif
    }

    private func standardCard(for item: JellyfinItem) -> some View {
        FocusableCard(opensMenuOnHold: true) {
            onItemSelected?(item)
        } content: { isFocused in
            MediaCard(
                item: item,
                imageURL: imageURLProvider(item),
                fallbackURL: fallbackURLProvider?(item),
                style: cardStyle,
                isFocused: isFocused,
                showsSeriesArtwork: showsSeriesArtwork,
                serverLabel: itemLabel?(item),
                presentation: presentation,
                showsContentLogo: showsContentLogos
            )
        }
        .mediaContextMenu(for: item) { onItemSelected?($0) }
    }
}

private struct MergeNextUpButton: View {
    let merge: () -> Void
    @State private var confirmsMerge = false

    var body: some View {
        Button {
            confirmsMerge = true
        } label: {
            Label("home.customize.mergeCwNextUp", systemImage: "arrow.triangle.merge")
                .labelStyle(.iconOnly)
                .font(.body.weight(.semibold))
                #if os(tvOS)
                .tvIconButtonFace(diameter: 56)
                #else
                .foregroundStyle(.primary)
                #endif
        }
        #if os(tvOS)
        .tvIconButtonStyle()
        #else
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .tint(.primary)
        #endif
        .accessibilityIdentifier("home.nextUp.merge")
        .alert("home.customize.mergeCwNextUp", isPresented: $confirmsMerge) {
            Button("home.customize.mergeCwNextUp.action", action: merge)
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text("home.customize.mergeCwNextUp.subtitle")
        }
    }
}

struct MediaRowHeading: View {
    let title: Text
    var subtitle: LocalizedStringKey? = nil
    var action: (() -> Void)? = nil
    var showsChevron = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            heading
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            if let subtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var heading: some View {
        Group {
            if let action {
                #if os(tvOS)
                Button(action: action) {
                    linkedTitle
                        .padding(.vertical, 7)
                        .padding(.trailing, 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SectionHeadingButtonStyle())
                .frame(maxWidth: .infinity, alignment: .leading)
                // Make the title reachable from every poster, including the far right.
                .focusSection()
                #else
                Button(action: action) {
                    linkedTitle
                    .padding(.vertical, subtitle == nil ? 6 : 0)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                #endif
            } else if showsChevron {
                linkedTitle.padding(.vertical, subtitle == nil ? 6 : 0)
            } else {
                title
            }
        }
    }

    private var linkedTitle: some View {
        HStack(spacing: 7) {
            title
            Image(systemName: "chevron.forward")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }
}

#if os(tvOS)
/// Keeps the heading aligned with its shelf while the remote highlights the label.
struct SectionHeadingButtonStyle: ButtonStyle {
    @Environment(\.isFocused) private var isFocused
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(isFocused ? 1.08 : 1, anchor: .leading)
            .opacity(isEnabled ? 1 : 0.4)
            .animation(reduceMotion ? nil : FocusResponse.settle, value: isFocused)
    }
}
#endif
