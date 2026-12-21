import SwiftUI

/// Bundles the tapped program + its (real or synthesized) channel so the
/// info sheet receives both atomically (same race fix as EPGSelection).
private struct ProgramSelection: Identifiable {
    let channel: JellyfinChannel
    let program: JellyfinProgram
    var id: String { "\(channel.id)-\(program.id)" }
}

/// Live TV "Übersicht": recommended programs in category rows. Reads the shared `LiveTimerStore`
/// for record/favorite state so the optimistic overlay stays consistent across segments.
struct LiveProgramsView<Header: View>: View {
    let model: LiveProgramsViewModel?
    let timers: LiveTimerStore
    /// The guide's channel list, used to upgrade a tapped program's synthesized channel to the real one.
    let guideChannels: [JellyfinChannel]
    let library: LibraryChannelStore
    /// True while the live player covers the screen. The rows are not worth refreshing behind it,
    /// and the moment it flips back is exactly when the snapshot has aged by a whole program (#96).
    let isPlayerPresented: Bool
    /// Whether the Live TV tab is the selected one. A background tab keeps its content in the
    /// hierarchy, so neither the task nor onDisappear can be trusted to stop the clock there.
    let isTabSelected: Bool
    var onWatchLive: ((LivePlaybackContext) -> Void)?
    let onRetryLibrary: () -> Void
    @ViewBuilder let sectionHeader: () -> Header

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var selection: ProgramSelection?
    @State private var expandedSection: OverviewSection?

    private enum OverviewSection: Hashable {
        case library
        case category(LiveProgramCategory)

        var title: LocalizedStringKey {
            switch self {
            case .library: "Каналы из медиатеки"
            case .category(let category): category.titleKey
            }
        }
    }

    /// The rows only have to describe "now" while someone is looking at them. The section is implicit:
    /// this view exists only while the overview segment is the selected one.
    private var isWatched: Bool { isTabSelected && !isPlayerPresented && scenePhase == .active }

    var body: some View {
        let channels = library.playableChannels
        let serverRows = model?.rows ?? [:]
        let isEmpty = channels.isEmpty && serverRows.isEmpty
        let isLoading = isEmpty && (library.isLoadingSchedule || model?.isLoading == true)
        VStack(spacing: 0) {
            if isEmpty { sectionHeader() }
            if isLoading {
                #if os(iOS) || os(tvOS)
                MobileLoadingGrid(style: .landscape)
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                #else
                ProgressView()
                #endif
            } else if isEmpty, let err = model?.loadError ?? library.errorMessage {
                ContentUnavailableView {
                    Label("livetv.loadFailed.title", systemImage: "tv.slash")
                } description: {
                    Text(err)
                } actions: {
                    Button("home.retry") {
                        if library.errorMessage != nil { onRetryLibrary() }
                        if let model, model.loadError != nil {
                            Task { await model.refresh() }
                        }
                    }
                    .accessibilityIdentifier("liveTV.overview.retry")
                }
            } else if isEmpty {
                ContentUnavailableView("Нет доступных каналов", systemImage: "tv.slash")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    sectionHeader()
                    LazyVStack(alignment: .leading, spacing: hSizeClass == .compact ? 24 : 40) {
                        if !channels.isEmpty {
                            ProgramRow(OverviewSection.library.title, onOpen: expand(.library, count: channels.count)) {
                                ForEach(channels.prefix(MobileBrowse.widePreviewLimit)) { channel in libraryCard(channel) }
                            }
                        }
                        ForEach(LiveProgramCategory.allCases) { category in
                            if let model, let programs = serverRows[category], !programs.isEmpty {
                                ProgramRow(category.titleKey, onOpen: expand(.category(category), count: programs.count)) {
                                    ForEach(programs.prefix(MobileBrowse.widePreviewLimit)) { program in
                                        programCard(program, model: model)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 16)
                }
                .drivesShellBar()
                #if os(iOS)
                .refreshable { await model?.refresh() }
                #endif
            }
        }
        .themedRootBackground()
        .navigationDestination(item: $expandedSection) { section in
            expandedPage(section)
                .detailCoverPush()
                #if os(tvOS)
                .hidesShellTabBar(true)
                #endif
        }
        #if os(iOS)
        .mobileLoadingTransition(isLoading)
        #endif
        // Ungated, so the first fill never depends on the appearance callbacks below.
        .task { await model?.load() }
        // Restarts whenever the rows become visible again: a returning player, a tab or section
        // switch, the app coming forward. Then it sleeps to the snapshot's own expiry rather than
        // polling, so a schedule that is not about to turn over costs nothing.
        .task(id: isWatched) {
            guard isWatched, let model else { return }
            await model.refreshIfExpired()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(model.secondsUntilExpiry()))
                guard !Task.isCancelled else { return }
                await model.refreshIfExpired()
            }
        }
        // A failed request can arrive after the program was dismissed. Only
        // the visible page should report it, never the hidden guide underneath.
        .alert(
            Text("livetv.recording.error.title"),
            isPresented: Binding(
                get: { isTabSelected && selection == nil && timers.recordingError != nil },
                set: { if !$0 { timers.recordingError = nil } }
            )
        ) {
            Button("common.ok", role: .cancel) {}
        } message: {
            Text(timers.recordingError ?? "")
        }
        // Full-screen cover, NOT .sheet: a tvOS sheet leaves the tab bar visible behind it and tvOS 26 re-templates the backgrounded bar gray. The cover covers the bar so it is never disturbed.
        .detailCover(item: $selection) { sel in
            ProgramInfoPopover(
                program: sel.program, channel: sel.channel,
                onWatchLive: onWatchLive,
                channelIsFavorite: timers.isFavorite(sel.channel.id),
                onToggleFavorite: { timers.toggleFavorite(channelID: sel.channel.id) },
                hasTimer: timers.effectiveTimerState(for: sel.program).timerId != nil,
                hasSeriesTimer: timers.effectiveTimerState(for: sel.program).seriesTimerId != nil,
                onToggleRecord: { timers.toggleRecord(program: sel.program) },
                onToggleSeriesRecord: { timers.toggleSeriesRecord(program: sel.program) })
            .alert(
                Text("livetv.recording.error.title"),
                isPresented: Binding(
                    get: { timers.recordingError != nil },
                    set: { if !$0 { timers.recordingError = nil } }
                )
            ) {
                Button("common.ok", role: .cancel) {}
            } message: {
                Text(timers.recordingError ?? "")
            }
        }
    }

    private func expand(_ section: OverviewSection, count: Int) -> (() -> Void)? {
        guard count > MobileBrowse.widePreviewLimit else { return nil }
        return { expandedSection = section }
    }

    @ViewBuilder
    private func expandedPage(_ section: OverviewSection) -> some View {
        #if os(iOS) || os(tvOS)
        MobileBrowsePage(title: Text(section.title)) { expandedGrid(section) }
        #else
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(section.title).font(.largeTitle.bold())
                    .padding(.horizontal, LayoutMetrics.current(hSizeClass).rowInset)
                expandedGrid(section)
            }
            .padding(.vertical, 16)
        }
        .themedRootBackground()
        #endif
    }

    private func expandedGrid(_ section: OverviewSection) -> some View {
        let metrics = LayoutMetrics.current(hSizeClass)
        let minimum: CGFloat = hSizeClass == .compact ? 140 : metrics.landscapeSize.width * 0.8
        let columns = [GridItem(.adaptive(minimum: minimum), spacing: metrics.gridSpacing, alignment: .top)]
        return LazyVGrid(columns: columns, alignment: .leading, spacing: metrics.gridSpacing) {
            switch section {
            case .library:
                ForEach(library.playableChannels) { libraryCard($0, fillsColumn: true) }
            case .category(let category):
                if let model {
                    ForEach(model.rows[category] ?? []) { programCard($0, model: model, fillsColumn: true) }
                }
            }
        }
        .padding(.horizontal, metrics.rowInset)
    }

    private func programCard(_ program: JellyfinProgram, model: LiveProgramsViewModel,
                             fillsColumn: Bool = false) -> some View {
        let channel = model.channel(for: program, guideChannels: guideChannels)
        let image = dependencies.jellyfinImageService.imageURL(
            itemID: program.id, serverID: program.serverID, imageType: .primary,
            tag: program.primaryImageTag, maxWidth: ImageWidth.wideCard)
        let fallback = channel.flatMap { channel in
            channel.primaryImageTag.flatMap { tag in
                dependencies.jellyfinImageService.imageURL(itemID: channel.id, serverID: channel.serverID,
                                                          tag: tag, maxWidth: ImageWidth.wideCard)
            }
        }
        return FocusableCard {
            guard let channel else { return }
            selection = ProgramSelection(channel: channel, program: program)
        } content: { isFocused in
            ProgramCard(program: program, imageURL: image, fallbackURL: fallback,
                        isFocused: isFocused, fillsColumn: fillsColumn)
        }
    }

    private func libraryCard(_ channel: LibraryChannel, fillsColumn: Bool = false) -> some View {
        let schedule = library.schedule(for: channel)
        return TimelineView(ChannelGuideTimeline(schedule: schedule)) { clock in
            let slots = schedule.programs(at: clock.date, count: 2)
            if let airing = slots.first {
                let program = airing.guideProgram(channel: channel, serverID: library.profile.serverID)
                let select = {
                    selection = ProgramSelection(channel: channel.guideChannel, program: program)
                }
                let isAiring = airing.start <= clock.date
                let next = isAiring ? slots.dropFirst().first : airing
                let nowLabel = isAiring ? String(localized: "livetv.channelList.now \(airing.title)") : "Пауза в эфире"
                let nextLabel = next.map {
                    let time = DateFormatter.guideShortTime.string(from: $0.start)
                    return String(localized: "livetv.channelList.next \($0.title) \(time)")
                }
                FocusableCard(action: select) { isFocused in
                    ProgramCard(program: program, imageURL: airing.isUnavailable ? nil : libraryImageURL(for: airing.item),
                                isFocused: isFocused, fillsColumn: fillsColumn, libraryChannel: channel,
                                currentTitle: isAiring ? airing.title : "Пауза в эфире", next: next)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(channel.name)
                .accessibilityValue(Text(verbatim: [nowLabel, nextLabel].compactMap { $0 }.joined(separator: ". ")))
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { select() }
                .accessibilityIdentifier("liveTV.overview." + channel.guideID)
            }
        }
    }

    private func libraryImageURL(for item: JellyfinItem) -> URL? {
        let backdrop = item.backdropImageTags?.first
        return dependencies.jellyfinImageService.imageURL(
            itemID: item.id, serverID: library.profile.serverID,
            imageType: backdrop == nil ? .primary : .backdrop,
            tag: backdrop ?? item.imageTags?.primary, maxWidth: ImageWidth.wideCard)
    }
}

/// One category row: title above a horizontal scroll of `ProgramCard`s. Mirrors `HorizontalMediaRow`.
private struct ProgramRow<Cards: View>: View {
    let titleKey: LocalizedStringKey
    let onOpen: (() -> Void)?
    @ViewBuilder let cards: () -> Cards

    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    private var metrics: LayoutMetrics { LayoutMetrics.current(hSizeClass) }

    init(_ titleKey: LocalizedStringKey, onOpen: (() -> Void)?, @ViewBuilder cards: @escaping () -> Cards) {
        self.titleKey = titleKey
        self.onOpen = onOpen
        self.cards = cards
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MediaRowHeading(title: Text(titleKey), action: onOpen)
                .padding(.leading, metrics.rowLeading(shellPaysLeading: shellPaysLeading))
                .padding(.trailing, metrics.rowInset)

            RowScrollView(
                leading: metrics.rowLeading(shellPaysLeading: shellPaysLeading),
                trailing: metrics.rowInset,
                vertical: metrics.rowVerticalPadding
            ) {
                LazyHStack(spacing: metrics.itemSpacing) {
                    cards()
                }
            }
            .focusSectionCompat()
        }
    }
}

/// 16:9 program card (mirrors `MediaCard.landscape`, 360x202): image + TV placeholder, semantic focus
/// stroke, title + channel/time subtitle (always rendered so cards in a row stay equal height).
private struct ProgramCard: View {
    let program: JellyfinProgram
    let imageURL: URL?
    var fallbackURL: URL? = nil
    let isFocused: Bool
    var fillsColumn = false
    var libraryChannel: LibraryChannel? = nil
    var currentTitle: String? = nil
    var next: LibraryChannelProgram? = nil

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass
    // Same 16:9 family as the genre, provider and library tiles, Large Cards included.
    private var card: CGSize {
        LayoutMetrics.current(hSizeClass)
            .tileSize(cardScale: dependencies.appearancePreferences.cardScale)
    }
    private var cardHeight: CGFloat { card.height }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LiveTVArtwork(imageURL: imageURL, fallbackURL: fallbackURL, symbol: "tv", isFocused: isFocused)
                .overlay(alignment: .bottomLeading) {
                    if let libraryChannel {
                        PersonalChannelLogo(channel: libraryChannel, size: min(52, cardHeight * 0.3))
                            .padding(8)
                    }
                }

            VStack(alignment: .leading, spacing: 4) {
                Text(libraryChannel?.name ?? program.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(currentTitle ?? subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let next {
                    Text("\(next.start.formatted(date: .omitted, time: .shortened)) · \(next.title)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .frame(width: fillsColumn ? nil : card.width, alignment: .leading)
    }

    private var subtitle: String {
        let channel = program.channelName ?? ""
        if let start = program.startDate {
            let time = start.formatted(date: .omitted, time: .shortened)
            return channel.isEmpty ? time : "\(channel) · \(time)"
        }
        return channel.isEmpty ? " " : channel
    }
}

struct LiveTVArtwork: View {
    let imageURL: URL?
    var fallbackURL: URL? = nil
    let symbol: String
    var isFocused = false

    var body: some View {
        Color.Theme.restFillFaint
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                AsyncCachedImage(url: imageURL, fallbackURL: fallbackURL) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Image(systemName: symbol)
                        .font(.title)
                        .foregroundStyle(.secondary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: ArtworkCorner.radius))
            .overlay(MediaFocusRing(cornerRadius: ArtworkCorner.radius, isFocused: isFocused))
    }
}
