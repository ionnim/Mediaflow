import SwiftUI

struct StatisticsRefreshButton: View {
    let model: StatisticsViewModel
    var onRefresh: (() -> Void)?

    var body: some View {
        Button {
            onRefresh?()
            Task { await model.loadSelection() }
        } label: {
            Label("common.refresh", systemImage: "arrow.clockwise")
                .labelStyle(.iconOnly)
                .foregroundStyle(.primary)
                #if os(tvOS)
                .modifier(TVLibraryFilterPill())
                #elseif os(iOS)
                .modifier(LibraryGlassPill())
                #else
                .frame(minWidth: 24, minHeight: 24)
                #endif
        }
        #if os(tvOS)
        .tvIconButtonStyle()
        #elseif os(iOS)
        .libraryToolbarButtonStyle(showsFocusOutline: false)
        #else
        .buttonStyle(.glass)
        #endif
        .disabled(model.isLoading)
        .accessibilityIdentifier("statistics.refresh")
    }
}

struct StatisticsLoadMore: View {
    let isLoading: Bool
    let action: @MainActor () async -> Void

    var body: some View {
        Button { Task { await action() } } label: {
            Text("stats.history.loadMore")
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .opacity(isLoading ? 0 : 1)
                .overlay { if isLoading { ProgressView() } }
        }
        .buttonStyle(.glass)
        .disabled(isLoading)
        .frame(maxWidth: .infinity)
    }
}

struct StatisticsPeriodMenu: View {
    @Binding var period: StatisticsPeriod

    var body: some View {
        statisticsGlassMenu(selected: period != .all) {
            Picker("stats.period.title", selection: $period) {
                ForEach(StatisticsPeriod.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            StatisticsPeriodLabel(title: period == .all ? String(localized: "stats.period.allShort") : period.title)
        }
        .accessibilityLabel(Text("stats.period.title"))
        .accessibilityValue(period.title)
    }
}

struct StatisticsPeriodLabel: View {
    let title: String

    var body: some View {
        Label {
            HStack(spacing: 6) {
                Text(title)
                Image(systemName: "chevron.down").font(.caption2.bold())
            }
        } icon: {
            Image(systemName: "calendar")
        }
    }
}

@MainActor
func statisticsGlassMenu<Content: View, LabelView: View>(selected: Bool, @ViewBuilder content: () -> Content,
                                                       @ViewBuilder label: () -> LabelView) -> some View {
    Menu(content: content) {
        #if os(tvOS)
        label().modifier(TVLibraryFilterPill(isSelected: selected))
        #elseif os(iOS)
        label().modifier(LibraryGlassPill(isSelected: selected))
        #else
        label().foregroundStyle(.primary)
        #endif
    }
    #if os(tvOS)
    .menuStyle(.button).tvIconButtonStyle()
    #elseif os(iOS)
    .menuIndicator(.hidden).libraryToolbarButtonStyle(showsFocusOutline: false)
    #else
    .menuStyle(.button).buttonStyle(.glass).menuIndicator(.hidden)
    #endif
}

/// These panels are few and vary greatly in height. Measure both before the scroll
/// view computes its extent, even if the first one is just outside the viewport.
struct StatisticsPanelPair<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let stacked = sizeClass == .compact || typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 20))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 20))
        layout { content() }
    }
}

func statisticsPosterKey(_ id: String) -> String {
    JellyfinStatisticsService.posterItemKey(id) ?? ""
}

/// A fixed artwork footprint keeps the row in place as catalog metadata arrives.
struct StatisticsMediaRow<Content: View>: View {
    let poster: URL?
    var fallback = "film"
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 12) {
            #if os(tvOS)
            StatisticsPoster(url: poster, width: 96, fallback: fallback)
            #else
            StatisticsPoster(url: poster, width: 48, fallback: fallback)
            #endif
            VStack(alignment: .leading, spacing: 4) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct StatisticsSearchField: View {
    let title: LocalizedStringKey
    @Binding var text: String

    var body: some View {
        #if os(tvOS)
        TextField(title, text: $text)
        #else
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(title, text: $text).textFieldStyle(.plain)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Label("search.clear", systemImage: "xmark.circle.fill")
                        .labelStyle(.iconOnly).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .glassEffect(.regular, in: .capsule)
        #endif
    }
}

struct StatisticsRows<Item: Identifiable, Content: View>: View {
    let items: [Item]
    @ViewBuilder let content: (Item) -> Content

    var body: some View {
        LazyVStack(spacing: 0) {
            ForEach(items) { item in
                content(item)
                    .overlay(alignment: .top) {
                        if item.id != items.first?.id { Divider().allowsHitTesting(false) }
                    }
            }
        }
        .background(.primary.opacity(0.055), in: .rect(cornerRadius: 18))
    }
}

struct StatisticsUserAvatar: View {
    let userID: String?
    let name: String
    let users: [JellyfinUser]
    @Environment(\.dependencies) private var dependencies

    var body: some View {
        ProfileAvatar.statistics(name: name, url: imageURL).accessibilityHidden(true)
    }

    private var imageURL: URL? {
        guard let userID, DeepLinkRoute.isItemID(userID) else { return nil }
        let user = users.first { JellyfinStatisticsService.sameID($0.id, userID) }
        return dependencies.jellyfinImageService.userProfileImageURL(
            userID: userID, tag: user?.primaryImageTag, allowMissingTag: true)
    }
}

/// Small lists in the library and personal panels use the same poster footprint as History.
struct StatisticsCatalogRows: View {
    let items: [JellyfinItem]
    let imageService: JellyfinImageService
    let select: (JellyfinItem) -> Void
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState

    var body: some View {
        let policy = dependencies.spoilerPolicy(userID: appState.activeUser?.id)
        VStack(spacing: 0) {
            ForEach(items) { item in
                if item.id != items.first?.id { Divider().padding(.horizontal, 12) }
                Button { select(item) } label: {
                    StatisticsMediaRow(poster: imageService.posterURL(for: item, maxWidth: ImageWidth.thumbnail)) {
                        HStack(spacing: 6) {
                            Text(policy.displayName(of: item))
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "chevron.forward").font(.caption.bold())
                                .foregroundStyle(.secondary).accessibilityHidden(true)
                        }
                        if let series = CollectionItemRow.seriesLine(for: item) {
                            Text(series).font(.caption).foregroundStyle(.secondary)
                        }
                        FlowLayout(spacing: 10) {
                            if let year = item.productionYear { Text(String(year)) }
                            if let ticks = item.runTimeTicks { Label(ticks.ticksToDurationDisplay, systemImage: "clock") }
                            if let plays = item.userData?.playCount, plays > 1 {
                                Label(plays.formatted(), systemImage: "repeat")
                            }
                        }
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                #if os(tvOS)
                .buttonStyle(.card)
                #else
                .buttonStyle(.plain)
                #endif
            }
        }
        .padding(.horizontal, -12)
    }
}

/// Keep labels next to the values when columns fold on smaller screens.
struct StatisticsSummaryRow<Heading: View, Values: View>: View {
    @ViewBuilder let heading: () -> Heading
    @ViewBuilder let values: () -> Values
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let compact = sizeClass == .compact || typeSize > .large
        let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 20))
        layout {
            HStack(spacing: 10) { heading() }
                .frame(maxWidth: compact ? .infinity : 220, alignment: .leading)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                values()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.subheadline)
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .accessibilityElement(children: .combine)
        #if os(tvOS)
        .focusable()
        #endif
    }
}

struct StatisticsValueRow<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) { content() }
        } else {
            GridRow(alignment: .lastTextBaseline) { content() }
        }
    }
}

struct StatisticsValue: View {
    let title: LocalizedStringKey
    let value: String
    var tint: StatisticsTint?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(value).font(.subheadline.weight(.semibold)).monospacedDigit()
                .foregroundStyle(tint?.color(in: scheme) ?? .primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct StatisticsExplanation: View {
    let text: String
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { expanded.toggle() } label: {
                Label(expanded ? "queue.collapse" : "detail.moreDetails",
                      systemImage: expanded ? "chevron.up" : "info.circle")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .buttonStyle(.glass)
            if expanded { StatisticsNotice(text: text) }
        }
    }
}
