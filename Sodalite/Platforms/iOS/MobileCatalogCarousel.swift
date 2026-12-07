import SwiftUI

struct MobileCatalogCarousel: View {
    let items: [SeerrMedia]
    let topInset: CGFloat
    let viewport: CGSize
    let genres: (SeerrMedia) -> [String]
    let isSaved: (SeerrMedia) -> Bool
    let canSave: (SeerrMedia) -> Bool
    let onSelect: (SeerrMedia) -> Void
    let onSave: (SeerrMedia) -> Void

    @Environment(\.shellPageIsShown) private var isShown
    @Environment(\.detailCoverStack) private var coverStack
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dependencies) private var dependencies
    private var layout = MobileHeroLayout()
    @State private var selection: Page?
    @State private var isMoving = false
    @State private var isVisible = false
    @State private var isHovering = false
    @State private var timing: PageTiming?

    static let slideLimit = 8
    private static let dwell: TimeInterval = 6
    private static let transitionDuration: TimeInterval = 0.34

    private enum Page: Hashable {
        case wrapBefore, item(String), wrapAfter
    }

    init(items: [SeerrMedia], topInset: CGFloat, viewport: CGSize, genres: @escaping (SeerrMedia) -> [String],
         isSaved: @escaping (SeerrMedia) -> Bool, canSave: @escaping (SeerrMedia) -> Bool,
         onSelect: @escaping (SeerrMedia) -> Void, onSave: @escaping (SeerrMedia) -> Void) {
        self.items = items
        self.topInset = topInset
        self.viewport = viewport
        self.genres = genres
        self.isSaved = isSaved
        self.canSave = canSave
        self.onSelect = onSelect
        self.onSave = onSave
        _selection = State(initialValue: items.first.map { .item($0.stableKey) })
    }

    private var selectedPage: Page {
        switch selection {
        case .item(let key) where items.contains(where: { $0.stableKey == key }): .item(key)
        case .wrapBefore where items.count > 1: .wrapBefore
        case .wrapAfter where items.count > 1: .wrapAfter
        default: .item(items.first?.stableKey ?? "")
        }
    }
    private var index: Int {
        switch selectedPage {
        case .wrapBefore: max(0, items.count - 1)
        case .wrapAfter: 0
        case .item(let key): items.firstIndex { $0.stableKey == key } ?? 0
        }
    }
    private var currentKey: String? { items.indices.contains(index) ? items[index].stableKey : nil }
    private var canRotate: Bool {
        isVisible && isShown && !isMoving && !isHovering && coverStack?.isPushed != true
            && scenePhase == .active && !reduceMotion
    }

    private struct Rotation: Equatable {
        let keys: [String]
        let activeKey: String?
    }

    private struct PageTiming {
        let key: String
        let started: Date
    }

    var body: some View {
        let rotation = Rotation(keys: items.map(\.stableKey), activeKey: canRotate ? currentKey : nil)
        layout.bannerBox(in: viewport)
            .overlay { pagedArtwork }
            .overlay(alignment: .topLeading) {
                Text("tab.catalog")
                    .font(.largeTitle.bold())
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.5), radius: 8)
                    .padding(.leading, layout.rowInset)
                    .padding(.top, topInset + 8)
                    .accessibilityAddTraits(.isHeader)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: layout.isPortrait ? .bottom : .bottomLeading) {
                MobileHeroPager(count: items.count, index: index, isTiming: canRotate && timing != nil,
                                progress: progress(at:), pageTitle: { items[$0].displayTitle },
                                onSelect: { changePage(to: items[$0].stableKey) },
                                onHover: { isHovering = $0 })
                    .padding(.leading, layout.pagerLeadingInset)
                    .padding(.bottom, layout.pagerBottomInset)
                    .accessibilityIdentifier("catalog.hero.pages")
            }
            .environment(\.colorScheme, .dark)
            .onScrollVisibilityChange(threshold: 0.5) { isVisible = $0 }
            .onChange(of: rotation.keys) { _, _ in
                if selection != selectedPage { selection = selectedPage }
            }
            .task(id: selectedPage) {
                let wrap = selectedPage
                guard wrap == .wrapBefore || wrap == .wrapAfter else { return }
                // A zero-motion page selection can move directly to the copy without a scroll phase change.
                try? await Task.sleep(for: .seconds(Self.transitionDuration + 0.06))
                if !Task.isCancelled, !isMoving { settleWrap() }
            }
            .task(id: rotation) {
                guard let key = rotation.activeKey, rotation.keys.count > 1,
                      let index = rotation.keys.firstIndex(of: key) else {
                    timing = nil
                    return
                }
                timing = PageTiming(key: key, started: .now)
                try? await Task.sleep(for: .seconds(Self.dwell))
                guard !Task.isCancelled else { return }
                changePage(to: rotation.keys[(index + 1) % rotation.keys.count])
            }
    }

    private var pagedArtwork: some View {
        GeometryReader { geometry in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    if items.count > 1, let last = items.last {
                        slide(last).frame(width: geometry.size.width, height: geometry.size.height).id(Page.wrapBefore)
                    }
                    ForEach(items, id: \.stableKey) { media in
                        slide(media).frame(width: geometry.size.width, height: geometry.size.height).id(Page.item(media.stableKey))
                    }
                    if items.count > 1, let first = items.first {
                        slide(first).frame(width: geometry.size.width, height: geometry.size.height).id(Page.wrapAfter)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize)
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $selection, anchor: .center)
            .onScrollPhaseChange { _, phase in
                isMoving = phase != .idle
                if phase == .idle { settleWrap() }
            }
        }
    }

    private func settleWrap() {
        let page = selectedPage
        guard page == .wrapBefore || page == .wrapAfter, let key = currentKey else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { selection = .item(key) }
    }

    private func progress(at date: Date) -> CGFloat {
        guard let timing, timing.key == currentKey else { return 0 }
        return CGFloat(max(0, min(1, date.timeIntervalSince(timing.started) / Self.dwell)))
    }

    private func slide(_ media: SeerrMedia) -> some View {
        let poster = dependencies.seerrImageURLs.poster(path: media.posterPath, size: .w780)
        let backdrop = dependencies.seerrImageURLs.backdrop(path: media.backdropPath, size: layout.isPortrait ? .original : .w1280)
        let usePoster = layout.isPortrait && dependencies.appearancePreferences.uprightArtwork == .poster
        let bottomInset = MobileHeroLayout.detailsBottomInset
            + (!layout.isPortrait && items.count > 1 ? MobileHeroPager.height + 18 : 0)

        return Button { onSelect(media) } label: {
            Color.Theme.surface
                .overlay {
                    AsyncCachedImage(url: usePoster ? poster : backdrop, fallbackURL: usePoster ? backdrop : poster) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Color.Theme.surface
                    }
                    .accessibilityHidden(true)
                }
                .clipped()
                .overlay { MobileHeroLayout.artworkShade }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: media.displayTitle))
        .accessibilityIdentifier("catalog.hero.artwork")
        .overlay(alignment: layout.isPortrait ? .bottom : .bottomLeading) {
            details(for: media)
                .padding(.leading, layout.rowInset)
                .padding(.trailing, layout.isPortrait ? layout.rowInset : layout.trailingInset)
                .padding(.bottom, bottomInset)
        }
    }

    private func details(for media: SeerrMedia) -> some View {
        VStack(alignment: layout.isPortrait ? .center : .leading, spacing: 10) {
            Text(verbatim: media.displayTitle)
                .font(.system(size: layout.titleSize, weight: .bold))
                .multilineTextAlignment(layout.isPortrait ? .center : .leading)
                .lineLimit(2)
                .accessibilityIdentifier("catalog.hero.title")

            HStack(spacing: 9) {
                Text(media.mediaType == .movie ? "catalog.mobile.movie" : "catalog.mobile.series")
                    .fontWeight(.semibold)
                let metadata = Array(genres(media).prefix(2)) + [media.displayYear].compactMap { $0 }
                if !metadata.isEmpty {
                    Text(verbatim: metadata.joined(separator: " · "))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }
                if let rating = media.voteAverage, rating > 0 {
                    Label {
                        Text(rating, format: .number.precision(.fractionLength(1)))
                    } icon: {
                        Image(systemName: "star.fill").foregroundStyle(.yellow)
                    }
                    .fixedSize()
                }
            }
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: .rect(cornerRadius: 14))

            if let overview = media.overview, !overview.isEmpty {
                Text(verbatim: overview)
                    .font(layout.isPortrait ? .footnote : .callout)
                    .foregroundStyle(.white.opacity(0.82))
                    .multilineTextAlignment(layout.isPortrait ? .center : .leading)
                    .lineLimit(2)
            }

            HStack(spacing: 10) {
                Button { onSelect(media) } label: {
                    Label("catalog.mobile.details", systemImage: "info.circle")
                        .font(.headline)
                        .padding(.horizontal, 6)
                }
                .catalogArtworkGlass()
                .accessibilityIdentifier("catalog.hero.details")

                let saved = isSaved(media)
                Button { onSave(media) } label: {
                    Image(systemName: saved ? "star.fill" : "star")
                        .foregroundStyle(saved ? .yellow : .white)
                }
                .catalogArtworkGlass(.circle)
                .disabled(!canSave(media))
                .accessibilityLabel(Text(saved ? "catalog.mobile.watchlist.remove" : "catalog.mobile.watchlist.add"))
                .accessibilityIdentifier("catalog.hero.watchlist")
            }
            .padding(.top, 4)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: layout.isPortrait ? .infinity : 640, alignment: layout.isPortrait ? .center : .leading)
    }

    private func changePage(to key: String) {
        let next: Page
        if items.count > 1, index == items.count - 1, key == items.first?.stableKey {
            next = .wrapAfter
        } else if items.count > 2, index == 0, key == items.last?.stableKey {
            next = .wrapBefore
        } else {
            next = .item(key)
        }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: Self.transitionDuration)) { selection = next }
    }
}
