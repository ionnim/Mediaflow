#if os(iOS) || os(tvOS)
import CoreText
import SwiftUI
#if os(iOS)
import MediaflowAI
#endif

extension MobileHomeSection {
    var title: LocalizedStringKey {
        switch self {
        case .row(.upcoming): "search.mobile.soon"
        case .row(.genres): "search.mobile.genres"
        case .row(let type): type.localizedTitle
        case .libraryLatest: "home.latestShows"
        case .requests: "home.mobile.requests"
        case .assistant: "home.mobile.assistant"
        case .recommendedMovies: "home.mobile.recommended"
        case .recentlyWatched: "home.mobile.watched"
        }
    }

    var subtitle: LocalizedStringKey? {
        switch self {
        case .row(.continueWatching): "home.mobile.continue.subtitle"
        case .requests: "home.mobile.requests.hint"
        case .row(.recentlyAdded): "home.mobile.added.subtitle"
        case .recommendedMovies: "home.mobile.recommended.subtitle"
        case .recentlyWatched: "home.mobile.watched.subtitle"
        default: nil
        }
    }
}

extension MobileHomeLayout.Option {
    var title: Text {
        if let libraryTitle { Text(verbatim: libraryTitle) } else { Text(section.title) }
    }

    var libraryTitle: String? {
        library.map { String(format: String(localized: "home.libraryLatest.format"), $0.name) }
    }

    var systemImage: String {
        switch section {
        case .row(let type): type.systemImage
        case .libraryLatest: library?.collectionType == "tvshows" ? "tv" : "film"
        case .requests: "tray"
        case .assistant: "sparkles"
        case .recommendedMovies: "star"
        case .recentlyWatched: "clock.arrow.circlepath"
        }
    }
}

struct MobileHomeRecommendations: View {
    let items: [JellyfinItem]?
    let isShown: Bool
    let imageURL: (JellyfinItem) -> URL?
    let onSelect: (JellyfinItem) -> Void
    let onOpenSection: () -> Void

    var body: some View {
        let section = MobileHomeSection.recommendedMovies
        if let items, !items.isEmpty {
            MobileRankedPosterShelf(title: Text(section.title), subtitle: section.subtitle, isShown: isShown,
                                    onOpenSection: onOpenSection) { width, animated in
                ForEach(Array(items.prefix(MobileBrowse.rankedPreviewLimit).enumerated()), id: \.element.originKey) { index, item in
                    MobileRankedPosterCard(rank: index + 1, title: item.name, width: width, animated: animated,
                                           opensMenuOnHold: true,
                                           onSelect: { onSelect(item) }) {
                        MediaCard(item: item, imageURL: imageURL(item), presentation: .artworkOnly,
                                  artworkSize: CGSize(width: width, height: width * 1.5))
                    }
                    .mediaContextMenu(for: item, open: onSelect)
                }
            }
        } else {
            MobileHomeEmptyRow(title: section.title, subtitle: section.subtitle,
                               message: items == nil ? nil : "home.mobile.recommended.empty",
                               onOpenSection: onOpenSection)
        }
    }
}

struct MobileRankedPosterShelf<Cards: View>: View {
    let title: Text
    let subtitle: LocalizedStringKey?
    let isShown: Bool
    let onOpenSection: () -> Void
    @ViewBuilder let cards: (CGFloat, Bool) -> Cards

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        VStack(alignment: .leading, spacing: 12) {
            MediaRowHeading(title: title, subtitle: subtitle, action: onOpenSection)
                .padding(.leading, metrics.rowLeading(shellPaysLeading: shellPaysLeading))
                .padding(.trailing, metrics.rowInset)
            MobileRankedPosterRow(isShown: isShown, cards: cards)
        }
    }
}

struct MobileRankedPosterRow<Cards: View>: View {
    let isShown: Bool
    @ViewBuilder let cards: (CGFloat, Bool) -> Cards

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var isInViewport = false

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        let width = metrics.posterSize.width * 1.44
        let animated = isShown && isInViewport && scenePhase == .active && !reduceMotion

        #if os(tvOS)
        RowScrollView(leading: metrics.rowLeading(shellPaysLeading: shellPaysLeading), trailing: metrics.rowInset,
                      vertical: metrics.rowVerticalPadding) {
            LazyHStack(spacing: metrics.itemSpacing) {
                cards(width, animated)
            }
        }
        .focusSection()
        .onScrollVisibilityChange(threshold: 0.1) { isInViewport = $0 }
        #else
        ScrollView(.horizontal) {
            LazyHStack(spacing: 12) {
                cards(width, animated)
            }
            .padding(.horizontal, metrics.rowInset)
        }
        .scrollIndicators(.hidden)
        .onScrollVisibilityChange(threshold: 0.1) { isInViewport = $0 }
        #endif
    }
}

struct MobileRankedPosterCard<Artwork: View>: View {
    let rank: Int
    let title: String
    let width: CGFloat
    let animated: Bool
    var opensMenuOnHold = false
    let onSelect: () -> Void
    @ViewBuilder let artwork: () -> Artwork

    var body: some View {
        #if os(tvOS)
        FocusableCard(opensMenuOnHold: opensMenuOnHold, action: onSelect, exposesButtonSemantics: true) { isFocused in
            MobileRankedPosterArtwork(rank: rank, width: width, animated: animated) {
                artwork()
                    .focusStroke(cornerRadius: MediaCardPresentation.artworkOnly.cornerRadius(for: .poster),
                                 isFocused: isFocused)
            }
        }
        .accessibilityLabel(Text(verbatim: "\(rank). \(title)"))
        #else
        Button(action: onSelect) {
            MobileRankedPosterArtwork(rank: rank, width: width, animated: animated, artwork: artwork)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "\(rank). \(title)"))
        #endif
    }
}

struct MobileRankedPosterPlaceholder: View {
    let rank: Int
    let width: CGFloat

    var body: some View {
        MobileRankedPosterArtwork(rank: rank, width: width, animated: false) {
            MobileLoadingArtwork()
                .frame(width: width, height: width * 1.5)
                .clipShape(RoundedRectangle(cornerRadius: MediaCardPresentation.artworkOnly.cornerRadius(for: .poster)))
        }
        .accessibilityHidden(true)
    }
}

private struct MobileRankedPosterArtwork<Artwork: View>: View {
    let rank: Int
    let width: CGFloat
    let animated: Bool
    @ViewBuilder let artwork: () -> Artwork

    var body: some View {
        let numberWidth = width * (rank < 10 ? 0.5 : 0.71)
        ZStack(alignment: .leading) {
            RecommendationNumber(rank: rank, animated: animated)
                .frame(width: numberWidth, height: width * 1.05)
                .accessibilityHidden(true)
            artwork().padding(.leading, numberWidth - width * 0.15)
        }
    }
}

private struct RecommendationNumber: View {
    let rank: Int
    let animated: Bool

    private static let paths = (1...MobileBrowse.rankedPreviewLimit).map { rank in
        Path(MobileRankedNumberStyle.outline(for: String(rank)).path)
    }

    var body: some View {
        let outline = Self.paths[rank - 1]
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !animated)) { context in
            let endpoints = MobileRankedNumberStyle.gradientEndpoints(at: animated ? context.date : nil)
            Canvas { graphics, size in
                let bounds = outline.boundingRect
                let margin: CGFloat = 4
                let scaleX = (size.width - 2 * margin) / bounds.width
                let scaleY = (size.height - 2 * margin) / bounds.height
                guard scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0 else { return }
                let transform = CGAffineTransform(
                    a: scaleX, b: 0, c: 0, d: -scaleY,
                    tx: margin - bounds.minX * scaleX, ty: margin + bounds.maxY * scaleY
                )
                graphics.stroke(outline.applying(transform), with: .linearGradient(
                    MobileRankedNumberStyle.gradient,
                    startPoint: CGPoint(x: size.width * endpoints.start.x, y: size.height * endpoints.start.y),
                    endPoint: CGPoint(x: size.width * endpoints.end.x, y: size.height * endpoints.end.y)
                ), style: StrokeStyle(lineWidth: MobileRankedNumberStyle.lineWidth, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

enum MobileRankedNumberStyle {
    typealias GradientEndpoints = (start: CGPoint, end: CGPoint)

    static let colors = [HomeAssistantPalette.pink, HomeAssistantPalette.violet,
                         HomeAssistantPalette.blue, HomeAssistantPalette.pink]
    static let gradient = Gradient(colors: colors)
    static let lineWidth: CGFloat = 3

    private static let fontSize: CGFloat = 100
    private static let font = CTFontCreateWithName(
        UIFont.systemFont(ofSize: fontSize, weight: .black).fontName as CFString, fontSize, nil
    )

    static func outline(for text: String, using baseFont: CTFont? = nil) -> (path: CGPath, capHeight: CGFloat) {
        let characters = Array(text.utf16)
        let font = CTFontCreateForString(baseFont ?? Self.font, text as CFString, CFRange(location: 0, length: characters.count))
        var glyphs = Array(repeating: CGGlyph(), count: characters.count)
        CTFontGetGlyphsForCharacters(font, characters, &glyphs, glyphs.count)

        let outline = CGMutablePath()
        var x: CGFloat = 0
        for var glyph in glyphs {
            if let path = CTFontCreatePathForGlyph(font, glyph, nil) {
                outline.addPath(path, transform: CGAffineTransform(translationX: x, y: 0))
            }
            var advance = CGSize.zero
            CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &advance, 1)
            x += advance.width
        }
        return (outline, CTFontGetCapHeight(font))
    }

    static func gradientEndpoints(at date: Date?) -> GradientEndpoints {
        let phase = (date?.timeIntervalSinceReferenceDate ?? 0) * 0.55
        let x = 0.6 * cos(phase)
        let y = 0.6 * sin(phase)
        return (CGPoint(x: 0.5 + x, y: 0.5 + y), CGPoint(x: 0.5 - x, y: 0.5 - y))
    }
}

struct MobileHomeEmptyRow: View {
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey? = nil
    let message: LocalizedStringKey?
    var onOpenSection: (() -> Void)? = nil
    var verbatimTitle: String? = nil
    var noticeAction: MobileHomeNotice.Action? = nil

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        VStack(alignment: .leading, spacing: 10) {
            MediaRowHeading(title: verbatimTitle.map { Text(verbatim: $0) } ?? Text(title),
                            subtitle: subtitle, action: onOpenSection)
            if let message {
                MobileHomeNotice(message: message, action: noticeAction)
            }
        }
        .padding(.leading, metrics.rowLeading(shellPaysLeading: shellPaysLeading))
        .padding(.trailing, metrics.rowInset)
        .focusSectionCompat()
    }
}

struct MobileHomeNotice: View {
    struct Action {
        let title: LocalizedStringKey
        let perform: () -> Void
    }

    let message: LocalizedStringKey
    let action: Action?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let action {
                #if os(tvOS)
                Button(action.title, action: action.perform)
                    .buttonStyle(.glass)
                    .tint(.primary)
                    .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
                #else
                Button(action: action.perform) {
                    Text(action.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .frame(minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(.white)
                .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
                #endif
            }
        }
        .padding(14)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct MobileHomeRequestsRow: View {
    let isShown: Bool
    let onOpenSection: () -> Void
    let onSelect: (SeerrMedia) -> Void
    let onConnectSeerr: (() -> Void)?

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.shellPaysLeadingInset) private var shellPaysLeading
    @Environment(\.scenePhase) private var scenePhase
    @State private var batch: Batch?
    @State private var revision = 0

    private struct Account: Equatable {
        let profile: ProfileKey
        let serverID: String
        let userID: Int
    }

    private struct Refresh: Equatable {
        let account: Account?
        let revision: Int
        let active: Bool
    }

    private struct Batch {
        let account: Account
        let revision: Int
        let state: LoadState
    }

    private enum LoadState {
        case loading([SeerrMedia?])
        case loaded([SeerrMedia], at: Date)
        case failed

        var emptyMessage: LocalizedStringKey? {
            switch self {
            case .loaded(let items, _) where items.isEmpty: "catalog.empty.noRequests"
            case .failed: "catalog.mobile.requests.unavailable"
            default: nil
            }
        }

        var slots: [SeerrMedia?] {
            switch self {
            case .loading(let slots): slots
            case .loaded(let items, _): items.map(Optional.some)
            case .failed: []
            }
        }
    }

    private var account: Account? {
        guard SeerrSurfacePolicy.browsingEnabled(appState: appState, appearance: dependencies.appearancePreferences),
              let profile = appState.profileKey,
              let serverID = appState.activeSeerrServer?.id,
              let userID = dependencies.myRequestsSeerrUserID else { return nil }
        return Account(profile: profile, serverID: serverID, userID: userID)
    }

    var body: some View {
        let refresh = Refresh(account: account, revision: revision, active: isShown && scenePhase == .active)
        let section = MobileHomeSection.requests
        let state = batch?.account == refresh.account ? batch?.state : nil
        let accountUnavailable = refresh.account == nil && !dependencies.isRestoringSeerrForActiveProfile
        let needsConnection = accountUnavailable && !appState.isSeerrConnected
        let message: LocalizedStringKey? = if needsConnection {
            "home.mobile.requests.connect"
        } else if accountUnavailable {
            "catalog.mobile.requests.unavailable"
        } else {
            state?.emptyMessage
        }
        Group {
            if let message {
                MobileHomeEmptyRow(title: section.title, subtitle: section.subtitle,
                                   message: message, onOpenSection: onOpenSection,
                                   noticeAction: needsConnection ? onConnectSeerr.map {
                                       .init(title: "settings.seerr.connect", perform: $0)
                                   } : nil)
            } else {
                posterShelf(section, slots: state?.slots ?? Array(repeating: nil, count: 8))
            }
        }
        .mobileLoadingTransition(message == nil)
        .task(id: refresh) { await load(refresh) }
        .onReceive(NotificationCenter.default.publisher(for: .seerrRequestsDidChange)) { _ in
            revision &+= 1
        }
    }

    private func posterShelf(_ section: MobileHomeSection, slots: [SeerrMedia?]) -> some View {
        let metrics = LayoutMetrics.current(sizeClass)
        let leading = metrics.rowLeading(shellPaysLeading: shellPaysLeading)
        let width = metrics.posterSize.width
        return VStack(alignment: .leading, spacing: 9) {
            MediaRowHeading(title: Text(section.title), subtitle: section.subtitle, action: onOpenSection)
                .padding(.leading, leading)
                .padding(.trailing, metrics.rowInset)

            RowScrollView(leading: leading, trailing: metrics.rowInset, vertical: shelfVerticalPadding) {
                LazyHStack(spacing: metrics.itemSpacing) {
                    ForEach(slots.indices, id: \.self) { index in
                        let media = slots[index]
                        Group {
                            if let media {
                                FocusableCard(action: { onSelect(media) }, exposesButtonSemantics: true) { isFocused in
                                    SeerrMediaCard(media: media, isFocused: isFocused,
                                                   presentation: .artworkOnly, artworkWidth: width)
                                }
                                .transition(.opacity)
                            } else {
                                MobileLoadingArtwork()
                                    .frame(width: width, height: width * 1.5)
                                    .clipShape(.rect(cornerRadius: MediaCardPresentation.artworkOnly.cornerRadius(for: .poster)))
                                    .transition(.opacity)
                            }
                        }
                        .mobileLoadingTransition(media == nil)
                    }
                }
            }
            .focusSectionCompat()
        }
    }

    private var shelfVerticalPadding: CGFloat {
        #if os(tvOS)
        LayoutMetrics.current(sizeClass).rowVerticalPadding
        #else
        2
        #endif
    }

    private func load(_ refresh: Refresh) async {
        guard refresh.active, let account = refresh.account else { return }
        let isCurrent = { !Task.isCancelled && self.account == account && revision == refresh.revision }
        guard isCurrent() else { return }
        let keepsPosters: Bool
        if let batch, batch.account == account, case .loaded(let items, let loadedAt) = batch.state {
            if batch.revision == refresh.revision,
               Date.now.timeIntervalSince(loadedAt) < HomeViewModel.refreshStaleSeconds { return }
            keepsPosters = !items.isEmpty
        } else {
            keepsPosters = false
        }
        if !keepsPosters { batch = nil }

        let result = try? await dependencies.seerrRequestService.myRequests(
            userID: account.userID, take: 50, skip: 0, sort: .added
        )
        guard isCurrent() else { return }
        guard let result else {
            if !keepsPosters { batch = Batch(account: account, revision: refresh.revision, state: .failed) }
            return
        }

        var seen = Set<String>()
        let titles = result.results.compactMap { request -> SeerrMedia? in
            guard request.requestedBy?.id == account.userID,
                  request.type == .movie || request.type == .tv,
                  let requestMedia = request.media, let tmdbID = requestMedia.tmdbId else { return nil }
            let media = SeerrMedia.stub(tmdbID: tmdbID, mediaType: request.type, mediaInfo: SeerrMediaInfo(requestMedia: requestMedia))
            return seen.insert(media.stableKey).inserted ? media : nil
        }
        let preview = titles.prefix(MobileBrowse.posterPreviewLimit)
        var slots = Array<SeerrMedia?>(repeating: nil, count: preview.count)
        if !keepsPosters && !slots.isEmpty {
            batch = Batch(account: account, revision: refresh.revision, state: .loading(slots))
        }
        let service = dependencies.seerrMediaService
        await withTaskGroup(of: (Int, SeerrMedia?).self) { group in
            for (index, title) in preview.enumerated() {
                group.addTask {
                    (index, try? await Self.details(for: title, service: service))
                }
            }
            for await (index, item) in group {
                guard isCurrent() else {
                    group.cancelAll()
                    break
                }
                guard let item else { continue }
                slots[index] = item
                if !keepsPosters {
                    batch = Batch(account: account, revision: refresh.revision, state: .loading(slots))
                }
            }
        }
        guard isCurrent() else { return }
        let items = slots.compactMap { $0 }
        if !titles.isEmpty && items.isEmpty {
            if !keepsPosters { batch = Batch(account: account, revision: refresh.revision, state: .failed) }
            return
        }
        batch = Batch(account: account, revision: refresh.revision, state: .loaded(items, at: .now))
    }

    private static func details(for title: SeerrMedia, service: SeerrMediaServiceProtocol) async throws -> SeerrMedia {
        switch title.mediaType {
        case .movie:
            let detail = try await service.movieDetail(tmdbID: title.id)
            return SeerrMedia(
                id: detail.id, mediaType: .movie, title: detail.title, name: nil,
                originalTitle: detail.originalTitle, originalName: nil, overview: detail.overview,
                posterPath: detail.posterPath, backdropPath: detail.backdropPath, releaseDate: detail.releaseDate,
                firstAirDate: nil, voteAverage: detail.voteAverage, mediaInfo: detail.mediaInfo ?? title.mediaInfo
            )
        default:
            let detail = try await service.tvDetail(tmdbID: title.id)
            return SeerrMedia(
                id: detail.id, mediaType: .tv, title: nil, name: detail.name,
                originalTitle: nil, originalName: detail.originalName, overview: detail.overview,
                posterPath: detail.posterPath, backdropPath: detail.backdropPath, releaseDate: nil,
                firstAirDate: detail.firstAirDate, voteAverage: detail.voteAverage, mediaInfo: detail.mediaInfo ?? title.mediaInfo
            )
        }
    }
}

struct MobileHomeMediaMenu: View {
    let item: JellyfinItem
    let onOpen: (JellyfinItem) -> Void

    var body: some View {
        Menu {
            MediaContextMenu(item: item, open: onOpen)
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        #if os(tvOS)
        .buttonStyle(.glass)
        .tint(.primary)
        #else
        .buttonStyle(.plain)
        #endif
        .accessibilityLabel(Text("player.moreOptions"))
    }
}

#if os(iOS)
struct MobileHomeAssistant: View {
    let isShown: Bool
    let profile: ProfileKey
    let search: MobileAssistantSearch
    let loadSuggestions: MobileAssistantSearch.Loader
    let imageURL: (JellyfinItem) -> URL?
    let onSelect: (JellyfinItem) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .title2) private var minimumBannerHeight: CGFloat = 216
    @State private var isVisible = false
    @State private var showsDiagnostics = false

    private var usesTabletBanner: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    private var isCurrentProfile: Bool { search.profile == profile }
    private var suggestion: JellyfinItem? { isCurrentProfile ? search.suggestion : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MediaRowHeading(title: Text("home.mobile.assistant"))
            recommendationCard
            if let suggestion {
                reactionButtons(for: suggestion)
            }
            if AssistantModelStore.shared.showsSearchDiagnostics {
                diagnostics
            }
        }
    }

    private var recommendationCard: some View {
        cardSurface
            .overlay {
                if let suggestion {
                    suggestionArtwork(suggestion)
                } else {
                    invitation
                }
            }
            .background {
                let animate = suggestion == nil && isShown && isVisible && !reduceMotion && scenePhase == .active
                HomeAssistantArtwork(animates: animate)
            }
            .foregroundStyle(.white)
            .clipShape(.rect(cornerRadius: 22))
            .frame(maxWidth: .infinity)
            .onScrollVisibilityChange(threshold: 0.2) { isVisible = $0 }
    }

    private var diagnostics: some View {
        let reset: (() -> Void)? = isCurrentProfile && search.canReset && !search.searching
            ? { search.reset(for: profile, load: loadSuggestions) } : nil
        return MobileAssistantDiagnostics(
            batch: isCurrentProfile ? search.result : nil, isExpanded: $showsDiagnostics, resetFeedback: reset,
            metrics: isCurrentProfile ? search.metrics : nil, searching: isCurrentProfile && search.searching,
            selectedModel: AssistantModelStore.shared.selected
        )
    }

    @ViewBuilder
    private var cardSurface: some View {
        if usesTabletBanner {
            Color.clear
                .containerRelativeFrame(.vertical) { height, _ in max(height * 0.25, minimumBannerHeight) }
                .frame(maxWidth: .infinity)
        } else {
            Color.clear
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                .frame(maxWidth: 420)
        }
    }

    private var invitation: some View {
        VStack(spacing: usesTabletBanner ? 10 : 15) {
            Image(systemName: "sparkles")
                .font(.system(size: 38, weight: .light))
                .shadow(color: .pink.opacity(0.75), radius: 17)
                .accessibilityHidden(true)
            Text("home.mobile.assistant.prompt")
                .font(.title2.weight(.semibold))
            Text(LocalizedStringKey(invitationMessage))
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.82))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 260)
            if isCurrentProfile && search.searching {
                loadingLabel
            } else {
                let canReset = isCurrentProfile && search.messageKey == "home.mobile.assistant.feedback.empty"
                Button {
                    if canReset {
                        search.reset(for: profile, load: loadSuggestions)
                    } else {
                        search.start(for: profile, load: loadSuggestions)
                    }
                } label: {
                    assistantButtonLabel(canReset ? "home.mobile.assistant.feedback.reset" : "home.mobile.assistant.action")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("home.assistant.find")
            }
        }
        .padding(.horizontal, 20)
        .multilineTextAlignment(.center)
    }

    private var invitationMessage: String {
        guard isCurrentProfile else { return "home.mobile.assistant.subtitle" }
        if search.buildingIndex { return "home.mobile.assistant.index.first" }
        return search.messageKey ?? "home.mobile.assistant.subtitle"
    }

    @ViewBuilder
    private var loadingLabel: some View {
        let title: LocalizedStringKey = if search.paused { "home.mobile.assistant.background.waiting" }
            else if search.buildingIndex { "home.mobile.assistant.index.loading" }
            else { "home.mobile.assistant.loading" }
        let label = Text(title)
            .font(.footnote.weight(.semibold))
            .frame(minHeight: 44)
        if isVisible && isShown && scenePhase == .active && !reduceMotion {
            label.phaseAnimator([false, true]) { text, dimmed in
                text.opacity(dimmed ? 0.72 : 1)
            } animation: { _ in
                .easeInOut(duration: 0.8)
            }
        } else {
            label
        }
    }

    private func suggestionArtwork(_ item: JellyfinItem) -> some View {
        GeometryReader { geometry in
            Button { onSelect(item) } label: {
                MediaCard(item: item, imageURL: imageURL(item), presentation: .imageOnly,
                          artworkSize: geometry.size)
            }
            .buttonStyle(.plain)
        }
    }

    private func assistantButtonLabel(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 18)
            .frame(minHeight: 44)
            .background(.white.opacity(0.16), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.32)) }
    }

    private func reactionButtons(for item: JellyfinItem) -> some View {
        HStack(spacing: 8) {
            Button {
                search.react(.like, to: item, for: profile, load: loadSuggestions)
            } label: {
                Label("home.mobile.assistant.similar", systemImage: "hand.thumbsup")
                    .frame(minHeight: 44)
            }
            .foregroundStyle(.primary)
            .accessibilityIdentifier("home.assistant.like")

            Button {
                search.react(.dislike, to: item, for: profile, load: loadSuggestions)
            } label: {
                Label("home.mobile.assistant.dislike", systemImage: "hand.thumbsdown")
                    .frame(minHeight: 44)
            }
            .foregroundStyle(.primary)
            .accessibilityIdentifier("home.assistant.dislike")

            Spacer(minLength: 0)
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) { search.closeCard() }
            } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(Text("common.close"))
            .accessibilityIdentifier("home.assistant.close")
            .foregroundStyle(.primary)
        }
        .buttonStyle(.glass)
        .font(.subheadline)
    }

}

struct MobileAssistantDiagnostics: View {
    let batch: MobileMovieRecommendations.Batch?
    @Binding var isExpanded: Bool
    var resetFeedback: (() -> Void)?
    var metrics: AssistantRunMetrics?
    var searching = false
    var selectedModel: AssistantModel?

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            if searching {
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    details(metrics?.snapshot)
                }
            } else {
                details(metrics?.snapshot)
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text("home.mobile.assistant.diagnostics.title")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                source.font(.footnote).foregroundStyle(.secondary)
            }
        }
        .tint(.primary)
        .padding(12)
        .background(.secondary.opacity(0.10), in: .rect(cornerRadius: 16))
        .accessibilityIdentifier("home.assistant.diagnostics")
    }

    private var source: Text {
        if searching { return Text("home.mobile.assistant.loading") }
        guard let batch else { return Text("home.mobile.assistant.diagnostics.idle") }
        if let model = batch.modelUsed(forCardAt: 0) {
            return Text("home.mobile.assistant.diagnostics.ai \(model.name)")
        }
        return batch.items.isEmpty ? Text("home.mobile.assistant.diagnostics.none")
            : Text("home.mobile.assistant.diagnostics.metadata")
    }

    private func details(_ data: AssistantRunMetrics.Snapshot?) -> some View {
        let usesHarrier = batch?.usedHarrier ?? ((data?.vectors ?? 0) > 0 || data?.indexBackend != nil)
        return VStack(alignment: .leading, spacing: 8) {
            LabeledContent("home.mobile.assistant.diagnostics.model") {
                Text(verbatim: batch?.model.provider.name ?? selectedModel?.asset.name ?? "Apple Intelligence")
                    .multilineTextAlignment(.trailing)
            }
            if let data, let backend = data.rankingBackend {
                LabeledContent("home.mobile.assistant.diagnostics.engine", value: backend)
            }
            if usesHarrier {
                LabeledContent("home.mobile.assistant.diagnostics.candidateSource",
                               value: data?.indexBackend.map { "Harrier · \($0)" } ?? AssistantModel.harrier.asset.name)
            } else if batch != nil {
                LabeledContent("home.mobile.assistant.diagnostics.candidateSource") {
                    Text("settings.assistant.index.jellyfin")
                }
            }
            if let data {
                if let fromCache = data.catalogueFromCache {
                    LabeledContent("home.mobile.assistant.diagnostics.catalogueSource") {
                        Text(fromCache ? "home.mobile.assistant.diagnostics.catalogueCache" : "home.mobile.assistant.diagnostics.catalogueServer")
                    }
                }
                count("home.mobile.assistant.diagnostics.libraryMovies", data.movies)
                if data.vectors > 0 || data.encoded > 0 {
                    count("home.mobile.assistant.diagnostics.vectors", data.vectors)
                    count("home.mobile.assistant.diagnostics.encoded", data.encoded)
                }
            }
            if let batch {
                count("home.mobile.assistant.diagnostics.candidates", batch.candidateCount)
                count("home.mobile.assistant.diagnostics.jellyfin", batch.jellyfinCandidateCount)
                count("home.mobile.assistant.diagnostics.picks", batch.model.selection == nil ? 0 : 1)
            }
            if batch != nil || data != nil {
                count("home.mobile.assistant.diagnostics.modelCandidates",
                      data?.candidates ?? batch?.model.input?.candidates ?? 0)
            }
            if let input = batch?.model.input {
                count("home.mobile.assistant.diagnostics.history", input.history)
                Text("home.mobile.assistant.diagnostics.signals \(input.watched) \(input.favorites) \(input.rated) \(input.reactions)")
            }
            if let batch, case .fallback(let reason) = batch.model.outcome {
                Text(explanation(for: reason))
            }
            if let data {
                measurements(data)
            } else if let batch {
                LabeledContent("home.mobile.assistant.diagnostics.elapsed", value: batch.elapsedMilliseconds.formatted())
            }
            if let resetFeedback {
                Button("home.mobile.assistant.feedback.reset", action: resetFeedback)
                    .foregroundStyle(.primary)
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.top, 6)
    }

    @ViewBuilder
    private func measurements(_ data: AssistantRunMetrics.Snapshot) -> some View {
        if searching, let stage = data.stage {
            LabeledContent("home.mobile.assistant.diagnostics.currentStage") { Text(stageKey(stage)) }
        }
        if data.passes > 0 {
            count("home.mobile.assistant.diagnostics.passes", data.passes)
            count("home.mobile.assistant.diagnostics.passCandidates", data.passCandidates)
            count("home.mobile.assistant.diagnostics.candidateEntries", data.candidateEntries)
        }
        if data.inputTokens > 0 { count("home.mobile.assistant.diagnostics.promptTokens", data.inputTokens) }
        if data.reusedProfileTokens > 0 {
            count("home.mobile.assistant.diagnostics.cachedProfileTokens", data.reusedProfileTokens)
            count("home.mobile.assistant.diagnostics.newInputTokens", data.inputTokens - data.reusedProfileTokens)
        }
        if data.profileCacheBytes > 0 {
            LabeledContent("home.mobile.assistant.diagnostics.profileCacheSize",
                           value: data.profileCacheBytes.formatted(.byteCount(style: .file)))
        }
        if data.outputTokens > 0 { count("home.mobile.assistant.diagnostics.outputTokens", data.outputTokens) }
        if data.contextTokens > 0 { count("home.mobile.assistant.diagnostics.contextTokens", data.contextTokens) }
        if data.modelBytes > 0 {
            LabeledContent("home.mobile.assistant.diagnostics.weights", value: data.modelBytes.formatted(.byteCount(style: .file)))
        }
        if let memory = data.peakBytes {
            LabeledContent("home.mobile.assistant.diagnostics.memory", value: memory.formatted(.byteCount(style: .memory)))
            if let baseline = data.baselineBytes {
                LabeledContent("home.mobile.assistant.diagnostics.memoryDelta",
                               value: (memory - min(memory, baseline)).formatted(.byteCount(style: .memory)))
            }
        }
        if let cpu = data.cpuPercent {
            LabeledContent("home.mobile.assistant.diagnostics.cpu", value: (cpu / 100).formatted(.percent.precision(.fractionLength(0))))
        }
        if data.peakBytes != nil {
            LabeledContent("home.mobile.assistant.diagnostics.thermal") {
                Text(LocalizedStringKey("home.mobile.assistant.diagnostics.thermal." + String(data.thermalState)))
            }
        }
        LabeledContent("home.mobile.assistant.diagnostics.total",
                       value: data.elapsed.formatted(.number.precision(.fractionLength(1))))
        ForEach(AssistantRunMetrics.Stage.allCases, id: \.rawValue) { stage in
            if let ms = data.milliseconds[stage] {
                LabeledContent(stageKey(stage), value: (ms / 1_000).formatted(.number.precision(.fractionLength(2))))
            }
        }
    }

    private func stageKey(_ stage: AssistantRunMetrics.Stage) -> LocalizedStringKey {
        LocalizedStringKey("home.mobile.assistant.diagnostics.stage." + stage.rawValue)
    }

    private func count(_ title: LocalizedStringKey, _ count: Int) -> some View {
        LabeledContent(title) { Text(count.formatted()) }
    }

    private func explanation(for reason: MobileMovieRecommendations.Fallback) -> LocalizedStringKey {
        switch reason {
        case .fewCandidates: "home.mobile.assistant.diagnostics.fewCandidates"
        case .noSignals: "home.mobile.assistant.diagnostics.noSignals"
        case .appleUnavailable: "home.mobile.assistant.diagnostics.appleUnavailable"
        case .missingWeights: "home.mobile.assistant.diagnostics.missingWeights"
        case .lowMemory: "home.mobile.assistant.diagnostics.lowMemory"
        case .noChoice: "home.mobile.assistant.diagnostics.noChoice"
        case .engineError: "home.mobile.assistant.diagnostics.engineError"
        case .timedOut: "home.mobile.assistant.diagnostics.timedOut"
        }
    }
}

#endif

struct MobileHomeMediaPage: View {
    let section: MobileHomeSection
    let emptyMessage: LocalizedStringKey
    let items: [JellyfinItem]
    let cardStyle: MediaCardStyle
    let imageURL: (JellyfinItem) -> URL?
    var fallbackURL: ((JellyfinItem) -> URL?)? = nil
    var showsSeriesArtwork = false
    var loadItems: (() async -> [JellyfinItem]?)? = nil
    var verbatimTitle: String? = nil

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var expandedItems: [JellyfinItem]?
    @State private var finishedLoading = false
    @State private var selectedItem: JellyfinItem?
    @State private var playItem: JellyfinItem?
    @State private var playFromBeginning = false
    @State private var query = ""

    #if os(tvOS)
    private struct TelevisionDestination: Identifiable {
        let item: JellyfinItem
        var autoPlay = false
        var fromBeginning = false

        var id: String { item.originKey }
    }

    private var televisionDestination: Binding<TelevisionDestination?> {
        Binding {
            if let playItem {
                return TelevisionDestination(item: playItem, autoPlay: true, fromBeginning: playFromBeginning)
            }
            return selectedItem.map { TelevisionDestination(item: $0) }
        } set: { destination in
            guard destination == nil else { return }
            selectedItem = nil
            playItem = nil
        }
    }
    #endif

    private var displayTitle: Text { verbatimTitle.map { Text(verbatim: $0) } ?? Text(section.title) }

    var body: some View {
        let shownItems = expandedItems ?? items
        let isLoading = shownItems.isEmpty && loadItems != nil && !finishedLoading
        let showsMediaList = section == .row(.continueWatching) || section == .recentlyWatched
        Group {
            if isLoading {
                if showsMediaList {
                    MobileBrowsePage(title: displayTitle) {
                        MobileLoadingRows().padding(.horizontal, LayoutMetrics.current(sizeClass).rowInset)
                    }
                } else {
                    MobileHomeArtworkGrid(title: displayTitle, style: cardStyle, isLoading: true) { _ in
                        EmptyView()
                    }
                }
            } else if shownItems.isEmpty {
                MobileBrowsePage(title: displayTitle) {
                    ContentUnavailableView {
                        Label { displayTitle } icon: { Image(systemName: "film.stack") }
                    } description: {
                        Text(emptyMessage)
                    }
                }
            } else if showsMediaList {
                mediaList(shownItems)
            } else {
                artworkGrid(shownItems)
            }
        }
        .mobileLoadingTransition(isLoading)
        .environment(\.playMediaItem, PlayMediaItemAction { item, fromBeginning in
            playFromBeginning = fromBeginning
            playItem = item
        })
        #if os(tvOS)
        .detailCover(item: televisionDestination) { destination in
            DetailRouterView(item: destination.item, autoPlay: destination.autoPlay,
                             autoPlayFromBeginning: destination.fromBeginning)
        }
        #else
        .detailCover(item: $selectedItem) { DetailRouterView(item: $0) }
        .detailCover(item: $playItem) {
            DetailRouterView(item: $0, autoPlay: true, autoPlayFromBeginning: playFromBeginning)
        }
        #endif
        .task {
            guard let loadItems else { return }
            let updated = await loadItems()
            guard !Task.isCancelled else { return }
            if let updated { expandedItems = updated }
            finishedLoading = true
        }
    }

    private func mediaList(_ items: [JellyfinItem]) -> some View {
        let showsSearch = section == .recentlyWatched
        let search = showsSearch ? query.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let filtered = matchingItems(items, search: search)
        return MobileBrowsePage(title: displayTitle, search: showsSearch ? $query : nil) {
            if filtered.isEmpty {
                ContentUnavailableView.search(text: search)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(filtered, id: \.originKey) { item in
                        MobileBrowseMediaRow(item: item, imageURL: imageURL(item), fallbackURL: fallbackURL?(item),
                                             showsSeriesArtwork: showsSeriesArtwork, showsResumeDetails: !showsSearch,
                                             onOpen: { selectedItem = $0 })
                            #if os(iOS)
                            .contextMenu {
                                if showsSearch {
                                    MediaContextMenu(item: item, open: { selectedItem = $0 })
                                }
                            }
                            #endif
                    }
                }
                .padding(.horizontal, LayoutMetrics.current(sizeClass).rowInset)
            }
        }
    }

    private func artworkGrid(_ items: [JellyfinItem]) -> some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = matchingItems(items, search: search)
        return MobileHomeArtworkGrid(title: displayTitle, style: cardStyle, search: $query,
                                     emptyQuery: filtered.isEmpty ? search : nil) { size in
            ForEach(filtered, id: \.originKey) { item in
                FocusableCard(opensMenuOnHold: true, action: { selectedItem = item },
                              exposesButtonSemantics: true) { focused in
                    MediaCard(item: item, imageURL: imageURL(item), fallbackURL: fallbackURL?(item),
                              style: cardStyle, isFocused: focused, showsSeriesArtwork: showsSeriesArtwork,
                              presentation: .imageOnly, artworkSize: size)
                }
                .mediaContextMenu(for: item) { selectedItem = $0 }
            }
        }
    }

    private func matchingItems(_ items: [JellyfinItem], search: String) -> [JellyfinItem] {
        guard !search.isEmpty else { return items }
        let spoilerPolicy = dependencies.spoilerPolicy(userID: appState.activeUser?.id)
        return items.filter { spoilerPolicy.displayName(of: $0).localizedStandardContains(search) }
    }
}

struct MobileBrowseMediaRow: View {
    enum Layout { case compact, expanded }

    let item: JellyfinItem
    let imageURL: URL?
    var fallbackURL: URL? = nil
    var showsSeriesArtwork = false
    var showsResumeDetails = false
    var layout: Layout = .compact
    let onOpen: (JellyfinItem) -> Void

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var thumbnailSize: CGSize {
        #if os(tvOS)
        let width: CGFloat = LayoutMetrics.tv.listPosterSize.width * 1.25
        #else
        let width: CGFloat = sizeClass == .compact ? 86 : 114
        #endif
        return CGSize(width: width, height: width * 9 / 16)
    }

    var body: some View {
        switch layout {
        case .compact: compactRow
        case .expanded: expandedRow
        }
    }

    private var compactRow: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                #if os(tvOS)
                FocusableCard(opensMenuOnHold: true, action: { onOpen(item) }, exposesButtonSemantics: true) { focused in
                    HStack(spacing: 18) {
                        artwork(size: thumbnailSize, isFocused: focused)
                        caption(font: .headline)
                    }
                    .contentShape(Rectangle())
                }
                .mediaContextMenu(for: item, open: onOpen)
                #else
                Button { onOpen(item) } label: {
                    HStack(spacing: 12) {
                        artwork(size: thumbnailSize)
                        caption(font: .headline)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                #endif
                MobileHomeMediaMenu(item: item, onOpen: onOpen)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 10)
            Divider().padding(.leading, thumbnailSize.width + 12)
        }
    }

    private var expandedRow: some View {
        Button { onOpen(item) } label: {
            HStack(alignment: .top, spacing: 14) {
                artwork(size: LayoutMetrics.current(sizeClass).posterSize, style: .poster)

                VStack(alignment: .leading, spacing: 8) {
                    caption(font: .title3.weight(.semibold))
                    if let overview = item.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !overview.isEmpty {
                        Text(verbatim: overview)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(5)
                            .spoilerVeil(for: item, style: .text)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func artwork(size: CGSize, style: MediaCardStyle = .landscape, isFocused: Bool = false) -> some View {
        MediaCard(item: item, imageURL: imageURL, fallbackURL: fallbackURL,
                  style: style, isFocused: isFocused, showsSeriesArtwork: showsSeriesArtwork, presentation: .imageOnly,
                  artworkSize: size)
            .accessibilityHidden(true)
    }

    private func caption(font: Font) -> some View {
        let details = metadata
        return VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title).font(font).lineLimit(2)
            if !details.isEmpty {
                Text(verbatim: details).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var title: String {
        if item.type == .episode, let seriesName = item.seriesName, !seriesName.isEmpty { return seriesName }
        return dependencies.spoilerPolicy(userID: appState.activeUser?.id).displayName(of: item)
    }

    private var metadata: String {
        if showsResumeDetails {
            let info = HomeResumeInfo(item: item)
            return [String(localized: info.actionTitle), info.details].filter { !$0.isEmpty }
                .joined(separator: EpisodeMetadataFormatter.separator)
        }
        return [item.productionYear.map(String.init), item.runTimeTicks.map(\.ticksToDurationDisplay)]
            .compactMap { $0 }.joined(separator: EpisodeMetadataFormatter.separator)
    }
}

struct MobileHomeArtworkGrid<Content: View>: View {
    let title: Text
    let style: MediaCardStyle
    var columnCount: Int? = nil
    var search: Binding<String>? = nil
    var emptyQuery: String? = nil
    var action: MobileBrowseAction? = nil
    var isLoading = false
    @ViewBuilder let content: (CGSize) -> Content

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        GeometryReader { geometry in
            let metrics = LayoutMetrics.current(sizeClass)
            let compact = sizeClass == .compact
            #if os(tvOS)
            let spacing = metrics.gridSpacing
            #else
            let spacing: CGFloat = compact ? 14 : 18
            #endif
            let available = max(1, geometry.size.width - 2 * metrics.rowInset)
            let scale = style == .poster ? 1 : dependencies.appearancePreferences.cardScale
            let minimum = metrics.size(for: style).width * (compact ? 0.85 : 1) * scale
            let count = max(1, columnCount ?? Int((available + spacing) / (minimum + spacing)))
            let width = max(1, (available - CGFloat(count - 1) * spacing) / CGFloat(count))
            let base = metrics.size(for: style)
            let height = width * base.height / base.width
            let columns = Array(repeating: GridItem(.fixed(width), spacing: spacing), count: count)

            MobileBrowsePage(title: title, search: search, action: action) {
                Group {
                    if isLoading {
                        MobileLoadingGrid(style: style, columns: columns, spacing: spacing)
                            .padding(.horizontal, metrics.rowInset)
                    } else if let emptyQuery {
                        ContentUnavailableView.search(text: emptyQuery)
                    } else {
                        LazyVGrid(columns: columns, spacing: spacing) {
                            content(CGSize(width: width, height: height))
                        }
                        .padding(.horizontal, metrics.rowInset)
                    }
                }
                .mobileLoadingTransition(isLoading)
            }
        }
    }
}

struct MobileHomeRequestsGrid: View {
    let viewModel: CatalogViewModel
    let title: Text
    var action: MobileBrowseAction? = nil
    let onSelect: (SeerrRequest) -> Void
    @Environment(\.dependencies) private var dependencies
    @State private var query = ""

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let requests = viewModel.myRequests.filter {
            search.isEmpty || viewModel.title(for: $0)?.localizedStandardContains(search) == true
        }
        MobileHomeArtworkGrid(title: title, style: .poster, search: $query,
                              emptyQuery: requests.isEmpty && !search.isEmpty ? search : nil, action: action,
                              isLoading: viewModel.myRequests.isEmpty && viewModel.isLoadingRequests) { size in
            ForEach(Array(requests.enumerated()), id: \.element.id) { index, request in
                if let id = request.media?.tmdbId {
                    let title = viewModel.title(for: request) ?? String(localized: "catalog.request.loadingTitle")
                    let media = SeerrMedia.stub(tmdbID: id, mediaType: request.type, title: title)
                    FocusableCard(action: { onSelect(request) }, exposesButtonSemantics: true) { focused in
                        SeerrMediaCard(
                            media: media, isFocused: focused,
                            posterURL: viewModel.posterURL(for: request, using: dependencies.seerrImageURLs),
                            presentation: .imageOnly, artworkWidth: size.width
                        )
                        #if os(tvOS)
                        .overlay(alignment: .bottomLeading) { SeerrEffectiveRequestBadge(request: request).padding(10) }
                        #endif
                    }
                    .onAppear {
                        if search.isEmpty, index >= requests.count - 5 {
                            Task { await viewModel.loadMoreMyRequests() }
                        }
                    }
                }
            }
        }
    }
}

struct MobileHomeRequestsPage: View {
    let onConnectSeerr: (() -> Void)?

    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @State private var viewModel: CatalogViewModel?
    @State private var revision = 0
    #if os(tvOS)
    @State private var showsSeerrSettings = false
    #endif

    private var connectAction: (() -> Void)? {
        #if os(tvOS)
        { showsSeerrSettings = true }
        #else
        onConnectSeerr
        #endif
    }

    private var userID: Int? {
        guard SeerrSurfacePolicy.browsingEnabled(appState: appState, appearance: dependencies.appearancePreferences)
        else { return nil }
        return dependencies.myRequestsSeerrUserID
    }

    var body: some View {
        Group {
            if userID == nil && !dependencies.isRestoringSeerrForActiveProfile {
                MobileBrowsePage(title: Text("home.mobile.requests")) {
                    ContentUnavailableView {
                        Label("home.mobile.requests", systemImage: "tray")
                    } description: {
                        if appState.isSeerrConnected {
                            Text("catalog.mobile.requests.unavailable")
                        } else if connectAction == nil {
                            Text("home.mobile.requests.connect")
                        }
                    } actions: {
                        if !appState.isSeerrConnected, let connectAction {
                            MobileHomeNotice(message: "home.mobile.requests.connect",
                                             action: .init(title: "settings.seerr.connect", perform: connectAction))
                                .frame(maxWidth: 520)
                        }
                    }
                }
            } else if let viewModel, userID != nil {
                CatalogMyRequestsView(viewModel: viewModel, showsArtworkGrid: true, artworkTitle: "home.mobile.requests",
                                      opensLibraryDetail: true)
            } else {
                MobileHomeArtworkGrid(title: Text("home.mobile.requests"), style: .poster,
                                      search: .constant(""), isLoading: true) { _ in
                    EmptyView()
                }
            }
        }
        #if os(tvOS)
        .navigationDestination(isPresented: $showsSeerrSettings) {
            SeerrSettingsView().themedNavigationDestination()
        }
        #endif
        .task(id: "\(appState.activeSeerrServer?.id ?? "")|\(userID ?? 0)|\(revision)") {
            guard let userID else {
                viewModel = nil
                return
            }
            let model = CatalogViewModel(
                discoverService: dependencies.seerrDiscoverService,
                requestService: dependencies.seerrRequestService,
                mediaService: dependencies.seerrMediaService,
                requiresRequesterMatch: true
            )
            viewModel = model
            await model.loadMyRequests(userID: userID)
        }
        .onReceive(NotificationCenter.default.publisher(for: .seerrRequestsDidChange)) { _ in
            revision &+= 1
        }
    }
}

#endif
