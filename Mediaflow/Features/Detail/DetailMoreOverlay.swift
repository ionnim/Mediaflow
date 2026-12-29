import SwiftUI
#if os(iOS) || os(tvOS)
import UIKit
#endif

func titleDetailSummary(for item: JellyfinItem) -> [String] {
    let runtime = item.runTimeTicks.flatMap { $0 > 0 ? $0.ticksToDurationDisplay : nil }
    return [item.productionYear.map(String.init), runtime, item.officialRating].compactMap { $0 }
}

struct DetailMoreOverlay: View {
    var heading: LocalizedStringKey = "detail.moreDetails"
    var title: String?
    let synopsis: String?
    var facts: TechFacts?
    var genres: [String] = []
    var summary: [String] = []
    var versionLabel: String?
    var onReveal: (() -> Void)?
    @Binding var isPresented: Bool

    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        #if os(tvOS)
        details
            .background { Color.Theme.surfaceElevated.ignoresSafeArea() }
            .environment(\.colorScheme, .dark)
            .onExitCommand { isPresented = false }
        #else
        VStack(spacing: 0) {
            DetailSheetHeader(title: heading, onClose: { isPresented = false })
            details
        }
        .presentationBackground(Material.detailSheet)
        #endif
    }

    private var details: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let title {
                    MoreDetailsBlock {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(verbatim: title).font(.title2.bold())
                            if !genres.isEmpty {
                                Text(verbatim: genres.joined(separator: " · "))
                                    .foregroundStyle(.secondary)
                            }
                            if !summary.isEmpty {
                                FlowLayout(alignment: .leading, spacing: 8) {
                                    ForEach(Array(summary.enumerated()), id: \.offset) { _, value in
                                        Text(verbatim: value)
                                            .font(.caption)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(Color.primary.opacity(0.09), in: .capsule)
                                    }
                                }
                            }
                            if let versionLabel, !versionLabel.isEmpty {
                                Text(verbatim: versionLabel).font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if let onReveal {
                    Button("spoiler.reveal", systemImage: "eye", action: onReveal)
                        .buttonStyle(.glass)
                } else if let synopsis, !synopsis.isEmpty {
                    ForEach(Array(TextBlockSplitter.split(synopsis).enumerated()), id: \.offset) { _, block in
                        MoreDetailsBlock {
                            Text(verbatim: block)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                } else if title == nil {
                    MoreDetailsBlock { Text("detail.noDescription").foregroundStyle(.secondary) }
                }
                if let facts, !facts.sections.isEmpty {
                    Divider().padding(.vertical, 8)
                    MoreDetailsFacts(sections: facts.sections)
                }
            }
            .padding(LayoutMetrics.current(sizeClass).rowInset)
            .frame(maxWidth: 980, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}

#if !os(tvOS)
struct DetailSheetHeader: View {
    let title: LocalizedStringKey
    let onClose: () -> Void

    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        Text(title)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, 52)
            .overlay(alignment: .trailing) {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .glassEffect(.regular.interactive(), in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("common.close"))
            }
            .padding(.horizontal, LayoutMetrics.current(sizeClass).rowInset)
            .padding(.top, 16)
    }
}
#endif

struct TitleDetailAbout: View {
    let title: String
    let isSeries: Bool
    let genres: [String]
    let synopsis: String?
    let information: [TechFacts.Row]
    let ratings: RatingDisplay
    var onReveal: (() -> Void)? = nil

    @State private var showsSynopsis = false
    #if os(tvOS)
    @FocusState private var synopsisFocused: Bool
    #endif
    private var heading: LocalizedStringKey { isSeries ? "detail.title.aboutSeries" : "detail.title.aboutMovie" }

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.titleDetailLocalScore) private var localScore
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var wideCardHeight: CGFloat = 178
    @ScaledMetric(relativeTo: .body) private var wideScoreWidth: CGFloat = 120
    private let wideSynopsisMinimum: CGFloat = 300
    #elseif os(tvOS)
    private let wideCardHeight: CGFloat = 290
    private let wideScoreWidth: CGFloat = 184
    private let wideSynopsisMinimum: CGFloat = 460
    #endif

    private var metrics: LayoutMetrics { LayoutMetrics.current(sizeClass) }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 10) {
                MediaRowHeading(title: Text(heading),
                                subtitle: "detail.title.about.subtitle")
                    .padding(.horizontal, metrics.rowInset)
                #if os(iOS) || os(tvOS)
                if showsWideOverview {
                    ViewThatFits(in: .horizontal) {
                        wideOverview
                        stackedOverview
                    }
                } else {
                    stackedOverview
                }
                #else
                stackedOverview
                #endif
            }

            if !information.isEmpty {
                TitleDetailFacts(rows: information)
                    .padding(.horizontal, metrics.rowInset)
                    #if os(tvOS)
                    .background(ReadOnlyFactsScroll().allowsHitTesting(false))
                    #endif
            }
        }
        .menuPresentation(isPresented: $showsSynopsis, panel: .plain) {
            DetailMoreOverlay(heading: heading, synopsis: synopsis, isPresented: $showsSynopsis)
        }
    }

    private var stackedOverview: some View {
        VStack(alignment: .leading, spacing: 10) {
            synopsisCard()
                .padding(.horizontal, metrics.rowInset)
            if showsScores {
                RowScrollView(leading: metrics.rowInset, trailing: metrics.rowInset, vertical: 3) {
                    scoreCards()
                }
                .focusSectionCompat()
            }
        }
    }

    #if os(iOS) || os(tvOS)
    private var showsWideOverview: Bool {
        #if os(tvOS)
        true
        #else
        UIDevice.current.userInterfaceIdiom == .pad && !dynamicTypeSize.isAccessibilitySize
        #endif
    }

    private var wideOverview: some View {
        #if os(tvOS)
        let spacing: CGFloat = 48
        #else
        let spacing = metrics.itemSpacing
        #endif
        return HStack(alignment: .top, spacing: spacing) {
            synopsisCard(height: wideCardHeight)
                .frame(minWidth: wideSynopsisMinimum, idealWidth: wideSynopsisMinimum, maxWidth: .infinity,
                       alignment: .leading)
            if showsScores {
                scoreCards(width: wideScoreWidth, height: wideCardHeight)
            }
        }
        .padding(.horizontal, metrics.rowInset)
    }
    #endif

    private var showsScores: Bool {
        (dependencies.appearancePreferences.showCriticRating && ratings.rottenTomatoes != nil)
            || (dependencies.appearancePreferences.showCommunityRating
                && (ratings.tmdb != nil || ratings.imdb != nil || ratings.community != nil || localScore != nil))
    }

    private func scoreCards(width: CGFloat? = nil, height: CGFloat? = nil) -> some View {
        HStack(spacing: metrics.itemSpacing) {
            if let score = ratings.rottenTomatoes, dependencies.appearancePreferences.showCriticRating {
                scoreCard(label: Text(verbatim: "Rotten Tomatoes"), width: width, height: height) {
                    RottenTomatoesLabel(score: score)
                }
            }
            if dependencies.appearancePreferences.showCommunityRating {
                if let score = ratings.tmdb {
                    scoreCard(label: Text(verbatim: "TMDB"), width: width, height: height) { scoreText(score) }
                }
                if let score = ratings.imdb {
                    scoreCard(label: Text(verbatim: "IMDb"), width: width, height: height) { scoreText(score) }
                }
                if let score = ratings.community {
                    scoreCard(label: Text("detail.title.libraryRating"), width: width, height: height) {
                        StarScoreLabel(score: score)
                    }
                }
                if let score = localScore {
                    scoreCard(label: Text("detail.title.localRating"), width: width, height: height) { scoreText(score) }
                }
            }
        }
    }

    private func synopsisCard(height: CGFloat? = nil) -> some View {
        synopsisControl(height: height)
            .accessibilityLabel(Text(onReveal == nil ? heading : "spoiler.reveal"))
            .accessibilityIdentifier("title-detail.synopsis-card")
    }

    private func synopsisControl(height: CGFloat?) -> some View {
        #if os(tvOS)
        Button(action: openSynopsis) {
            synopsisContent(height: height, focused: synopsisFocused)
        }
        .buttonStyle(EpisodeCardButtonStyle())
        .focused($synopsisFocused)
        #else
        FocusableCard(action: openSynopsis, exposesButtonSemantics: true) { focused in
            synopsisContent(height: height, focused: focused)
        }
        #endif
    }

    private func openSynopsis() {
        if let onReveal { onReveal() } else { showsSynopsis = true }
    }

    private func synopsisContent(height: CGFloat?, focused: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(verbatim: title).font(.headline).lineLimit(1)
            if !genres.isEmpty {
                Text(verbatim: genres.joined(separator: ", "))
                    .font(.caption2.weight(.semibold)).textCase(.uppercase)
                    .foregroundStyle(.secondary).lineLimit(1)
            }
            if let synopsis, !synopsis.isEmpty {
                Text(verbatim: synopsis)
                    .font(.subheadline)
                    .lineLimit(height == nil ? 7 : 5)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(Color.primary.opacity(0.8))
            }
        }
        .padding(16)
        .frame(maxWidth: height == nil ? 760 : .infinity, minHeight: height, alignment: .leading)
        .background(Color.Theme.titleDetailCardFill, in: .rect(cornerRadius: 14))
        .focusStroke(RoundedRectangle(cornerRadius: 14), isFocused: focused)
        .contentShape(Rectangle())
    }

    private var cardHeight: CGFloat {
        #if os(tvOS)
        96
        #else
        68
        #endif
    }

    private func scoreText(_ score: Double) -> some View {
        Text(score, format: .number.precision(.fractionLength(1)))
    }

    private func scoreCard<Score: View>(label: Text, width: CGFloat?, height: CGFloat?,
                                       @ViewBuilder score: () -> Score) -> some View {
        let isTall = height != nil
        let caption = label.font(isTall ? .subheadline.weight(.semibold) : .caption)
            .foregroundStyle(.secondary)
        return VStack(spacing: 8) {
            if isTall { caption }
            score()
                .font(isTall ? .largeTitle.bold() : .title3.bold())
                .lineLimit(1)
                .minimumScaleFactor(0.65)
            if !isTall { caption }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, isTall ? 10 : 16)
        .frame(minWidth: 80)
        .frame(width: width, height: height ?? cardHeight)
        .background(Color.Theme.titleDetailCardFill, in: .rect(cornerRadius: 14))
        .accessibilityElement(children: .combine)
    }
}

private struct TitleDetailFacts: View {
    let rows: [TechFacts.Row]
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #endif

    private var allowsColumns: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad && !dynamicTypeSize.isAccessibilitySize
        #else
        true
        #endif
    }

    var body: some View {
        MoreDetailsBlock(isFocusable: false) {
            VStack(alignment: .leading, spacing: 16) {
                Text("detail.title.information").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                if allowsColumns {
                    ViewThatFits(in: .horizontal) {
                        // Five, six and nine fields balance better in three columns.
                        if rows.count >= 4 && ![5, 6, 9].contains(rows.count) { grid(4) }
                        if rows.count >= 3 { grid(3) }
                        if rows.count >= 2 { grid(2) }
                        grid(1)
                    }
                } else {
                    grid(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func grid(_ count: Int) -> some View {
        #if os(tvOS)
        let minimum: CGFloat = 340
        let spacing: CGFloat = 36
        #else
        let minimum: CGFloat = 208
        let spacing: CGFloat = 22
        #endif
        let column = GridItem(.flexible(minimum: 0), spacing: spacing, alignment: .topLeading)
        let width = CGFloat(count) * minimum + CGFloat(count - 1) * spacing
        return LazyVGrid(columns: Array(repeating: column, count: count), alignment: .leading,
                         spacing: count == 1 ? 12 : spacing) {
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 4) {
                    label(row.label).font(.subheadline)
                    Text(verbatim: row.value).font(.footnote).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(idealWidth: count == 1 ? nil : width, maxWidth: .infinity, alignment: .leading)
    }

    private func label(_ label: TechFacts.RowLabel) -> Text {
        switch label {
        case .key(let key): Text(key)
        case .verbatim(let text): Text(verbatim: text)
        }
    }
}

private struct MoreDetailsFacts: View {
    let sections: [TechFacts.Section]

    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #endif

    var body: some View {
        #if os(iOS)
        if showsColumns {
            ViewThatFits(in: .horizontal) {
                columnsRow(wideColumns)
                if wideColumns.count == 3 {
                    VStack(alignment: .leading, spacing: 28) {
                        columnsRow(Array(wideColumns.prefix(2)))
                        sectionList(wideColumns[2])
                            .frame(idealWidth: 220, maxWidth: .infinity, alignment: .leading)
                    }
                }
                sectionList(sections)
            }
        } else {
            sectionList(sections)
        }
        #else
        sectionList(sections)
        #endif
    }

    #if os(iOS)
    private var showsColumns: Bool {
        UIDevice.current.userInterfaceIdiom == .pad && !dynamicTypeSize.isAccessibilitySize
    }

    private var wideColumns: [[TechFacts.Section]] {
        let information = sections.filter { $0.id == "about" }
        let languages = sections.filter { $0.id == "languages" }
        let video = sections.filter { $0.id == "video" }
        let remaining = sections.filter { $0.id != "about" && $0.id != "languages" && $0.id != "video" }
        return [information, languages, video + remaining].filter { !$0.isEmpty }
    }

    private func columnsRow(_ columns: [[TechFacts.Section]]) -> some View {
        HStack(alignment: .top, spacing: 26) {
            ForEach(columns, id: \.first?.id) { column in
                sectionList(column)
                    .frame(minWidth: 210, idealWidth: 220, maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }
    #endif

    private func sectionList(_ sections: [TechFacts.Section]) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            ForEach(sections) { section in
                block(section.title) {
                    switch section.id {
                    case "video":
                        let bitrate = rows(in: "file").filter { $0.id == "bitrate" }
                        valueText(joinValues(section.rows + bitrate))
                    case "file":
                        let hasVideo = !rows(in: "video").isEmpty
                        let properties = section.rows.filter {
                            $0.id != "filename" && ($0.id != "bitrate" || !hasVideo)
                        }
                        if !properties.isEmpty { valueText(joinValues(properties)) }
                        if let name = section.rows.first(where: { $0.id == "filename" })?.value {
                            valueText(name)
                        }
                    default:
                        ForEach(section.rows) { row in
                            fact(row, accessibilityBadge: section.id == "accessibility")
                        }
                    }
                }
            }
        }
    }

    private func rows(in id: String) -> [TechFacts.Row] { sections.first { $0.id == id }?.rows ?? [] }

    private func joinValues(_ rows: [TechFacts.Row]) -> String { rows.map(\.value).joined(separator: " · ") }

    private func block<Content: View>(_ title: LocalizedStringKey, @ViewBuilder rows: @escaping () -> Content) -> some View {
        MoreDetailsBlock() {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                rows()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func fact(_ row: TechFacts.Row, accessibilityBadge: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if accessibilityBadge {
                label(row.label).font(.caption2.weight(.semibold))
                    .padding(.horizontal, 3)
                    .overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(.primary) }
            } else {
                label(row.label).font(.subheadline)
            }
            if row.id == "audio" || row.id == "subtitles" {
                ExpandableTechnicalText(value: row.value)
            } else {
                valueText(row.value)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func valueText(_ value: String) -> some View {
        Text(verbatim: value).font(.footnote).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func label(_ label: TechFacts.RowLabel) -> Text {
        switch label {
        case .key(let key): Text(key)
        case .verbatim(let text): Text(verbatim: text)
        }
    }
}

private struct ExpandableTechnicalText: View {
    let value: String

    @State private var isExpanded = false
    @State private var displayedHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0

    private var text: some View {
        Text(verbatim: value).font(.footnote).foregroundStyle(.secondary)
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            text
                .lineLimit(isExpanded ? nil : 7)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { displayedHeight = $0 }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(alignment: .topLeading) {
                    text.fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
                        .hidden()
                }
            if isExpanded || (displayedHeight > 0 && fullHeight > displayedHeight + 1) {
                Button {
                    isExpanded.toggle()
                } label: {
                    Text(isExpanded ? "detail.title.collapseTracks" : "detail.title.more")
                        .font(.footnote.bold()).textCase(.uppercase)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct MoreDetailsBlock<Content: View>: View {
    var isFocusable = true
    @ViewBuilder let content: () -> Content
    @FocusState private var isFocused: Bool

    var body: some View {
        #if os(tvOS)
        content()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(isFocusable && isFocused ? Color.Theme.focusFill : .clear, in: .rect(cornerRadius: 14))
            .focusableSurface(isFocusable)
            .focused($isFocused)
        #else
        content()
        #endif
    }
}

#if os(tvOS)
/// Scrolls the end of the page when the remote has no next focusable control.
private struct ReadOnlyFactsScroll: UIViewRepresentable {
    func makeUIView(context: Context) -> ScrollAnchor { ScrollAnchor() }
    func updateUIView(_ uiView: ScrollAnchor, context: Context) {}

    final class ScrollAnchor: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            let notification = UIFocusSystem.movementDidFailNotification
            NotificationCenter.default.removeObserver(self, name: notification, object: nil)
            if window != nil {
                NotificationCenter.default.addObserver(self, selector: #selector(scrollAfterFocusMoveFails),
                                                       name: notification, object: nil)
            }
        }

        @objc private func scrollAfterFocusMoveFails(_ notification: Notification) {
            guard let context = notification.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
                  let scrollView = enclosingScrollView else { return }
            let movesDown = context.focusHeading.contains(.down)
            guard movesDown || context.focusHeading.contains(.up) else { return }

            var focusEnvironment: (any UIFocusEnvironment)? = context.previouslyFocusedItem
            while let environment = focusEnvironment, environment !== scrollView {
                focusEnvironment = environment.parentFocusEnvironment
            }
            guard focusEnvironment != nil else { return }

            let viewport = scrollView.bounds
            let factsTop = convert(bounds, to: scrollView).minY
            let step = viewport.height * 0.65
            guard movesDown ? viewport.maxY + step >= factsTop : viewport.minY >= factsTop else { return }

            let top = -scrollView.adjustedContentInset.top
            let bottom = max(top, scrollView.contentSize.height - viewport.height + scrollView.adjustedContentInset.bottom)
            let target = min(bottom, max(top, viewport.minY + (movesDown ? step : -step)))
            guard abs(target - viewport.minY) > 1 else { return }
            scrollView.setContentOffset(CGPoint(x: viewport.minX, y: target), animated: !UIAccessibility.isReduceMotionEnabled)
        }

        private var enclosingScrollView: UIScrollView? {
            var ancestor = superview
            while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
            return ancestor as? UIScrollView
        }
    }
}
#endif
