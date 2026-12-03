#if os(iOS)
import CoreText
import SwiftUI

enum MobileHomeSection: Hashable {
    case continueWatching, requests, recentlyAdded, recommendedMovies, recentlyWatched

    var title: LocalizedStringKey {
        switch self {
        case .continueWatching: HomeRowType.continueWatching.localizedTitle
        case .requests: "home.mobile.requests"
        case .recentlyAdded: HomeRowType.recentlyAdded.localizedTitle
        case .recommendedMovies: "home.mobile.recommended"
        case .recentlyWatched: "home.mobile.watched"
        }
    }

    var subtitle: LocalizedStringKey {
        switch self {
        case .continueWatching: "home.mobile.continue.subtitle"
        case .requests: "home.mobile.requests.hint"
        case .recentlyAdded: "home.mobile.added.subtitle"
        case .recommendedMovies: "home.mobile.recommended.subtitle"
        case .recentlyWatched: "home.mobile.watched.subtitle"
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
    let subtitle: LocalizedStringKey
    let isShown: Bool
    let onOpenSection: () -> Void
    @ViewBuilder let cards: (CGFloat, Bool) -> Cards

    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MediaRowHeading(title: title, subtitle: subtitle, action: onOpenSection)
                .padding(.horizontal, LayoutMetrics.current(sizeClass).rowInset)
            MobileRankedPosterRow(isShown: isShown, cards: cards)
        }
    }
}

struct MobileRankedPosterRow<Cards: View>: View {
    let isShown: Bool
    @ViewBuilder let cards: (CGFloat, Bool) -> Cards

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var isInViewport = false

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        let width = metrics.posterSize.width * 1.44
        let animated = isShown && isInViewport && scenePhase == .active && !reduceMotion

        ScrollView(.horizontal) {
            LazyHStack(spacing: 12) {
                cards(width, animated)
            }
            .padding(.horizontal, metrics.rowInset)
        }
        .scrollIndicators(.hidden)
        .onScrollVisibilityChange(threshold: 0.1) { isInViewport = $0 }
    }
}

struct MobileRankedPosterCard<Artwork: View>: View {
    let rank: Int
    let title: String
    let width: CGFloat
    let animated: Bool
    let onSelect: () -> Void
    @ViewBuilder let artwork: () -> Artwork

    var body: some View {
        Button(action: onSelect) {
            MobileRankedPosterArtwork(rank: rank, width: width, animated: animated, artwork: artwork)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "\(rank). \(title)"))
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

    static let colors = [MobileAssistantPalette.pink, MobileAssistantPalette.violet,
                         MobileAssistantPalette.blue, MobileAssistantPalette.pink]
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

private enum MobileAssistantPalette {
    static let pink = Color(red: 0.87, green: 0.34, blue: 0.72)
    static let violet = Color(red: 0.42, green: 0.32, blue: 0.93)
    static let blue = Color(red: 0.23, green: 0.66, blue: 0.87)
}

struct MobileHomeEmptyRow: View {
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey? = nil
    let message: LocalizedStringKey?
    var onOpenSection: (() -> Void)? = nil

    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let inset = LayoutMetrics.current(sizeClass).rowInset
        VStack(alignment: .leading, spacing: 10) {
            MediaRowHeading(title: Text(title), subtitle: subtitle, action: onOpenSection)
            if let message {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .padding(.horizontal, inset)
    }
}

struct MobileHomeRequestsRow: View {
    let isShown: Bool
    let onOpenSection: () -> Void
    let onSelect: (SeerrMedia) -> Void

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.scenePhase) private var scenePhase
    @State private var batch: Batch?
    @State private var revision = 0

    private struct Account: Equatable {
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
        let loadedAt: Date
        let items: [SeerrMedia]
    }

    private var account: Account? {
        guard SeerrSurfacePolicy.browsingEnabled(appState: appState, appearance: dependencies.appearancePreferences),
              let serverID = appState.activeSeerrServer?.id,
              let userID = dependencies.myRequestsSeerrUserID else { return nil }
        return Account(serverID: serverID, userID: userID)
    }

    var body: some View {
        let refresh = Refresh(account: account, revision: revision, active: isShown && scenePhase == .active)
        Group {
            if let batch, batch.account == refresh.account, !batch.items.isEmpty {
                SeerrHorizontalMediaRow(
                    title: "home.mobile.requests",
                    items: batch.items,
                    onItemSelected: onSelect,
                    presentation: .artworkOnly,
                    subtitle: MobileHomeSection.requests.subtitle,
                    onOpenSection: onOpenSection
                )
            } else {
                MobileHomeEmptyRow(
                    title: "home.mobile.requests",
                    subtitle: MobileHomeSection.requests.subtitle,
                    message: refresh.account == nil ? "home.mobile.requests.connect"
                        : batch?.account == refresh.account ? "catalog.empty.noRequests" : nil,
                    onOpenSection: onOpenSection
                )
            }
        }
        .task(id: refresh) { await load(refresh) }
        .onReceive(NotificationCenter.default.publisher(for: .seerrRequestsDidChange)) { _ in
            revision &+= 1
        }
    }

    private func load(_ refresh: Refresh) async {
        guard refresh.active, let account = refresh.account else { return }
        if let batch, batch.account == account, batch.revision == refresh.revision,
           Date.now.timeIntervalSince(batch.loadedAt) < HomeViewModel.refreshStaleSeconds {
            return
        }

        guard let result = try? await dependencies.seerrRequestService.myRequests(
            userID: account.userID, take: 50, skip: 0, sort: .added
        ), !Task.isCancelled, self.account == account else { return }

        var seen = Set<String>()
        let titles = result.results.compactMap { request -> SeerrMedia? in
            guard request.requestedBy?.id == account.userID,
                  request.type == .movie || request.type == .tv,
                  let requestMedia = request.media, let tmdbID = requestMedia.tmdbId else { return nil }
            let media = SeerrMedia.stub(tmdbID: tmdbID, mediaType: request.type, mediaInfo: SeerrMediaInfo(requestMedia: requestMedia))
            return seen.insert(media.stableKey).inserted ? media : nil
        }
        let service = dependencies.seerrMediaService
        let items = await withTaskGroup(of: (Int, SeerrMedia?).self) { group in
            for (index, title) in titles.prefix(MobileBrowse.posterPreviewLimit).enumerated() {
                group.addTask {
                    (index, try? await Self.details(for: title, service: service))
                }
            }
            var loaded: [(Int, SeerrMedia)] = []
            for await (index, item) in group {
                if let item { loaded.append((index, item)) }
            }
            return loaded.sorted { $0.0 < $1.0 }.map { $0.1 }
        }
        guard !Task.isCancelled, self.account == account else { return }
        if !titles.isEmpty && items.isEmpty { return }
        batch = Batch(account: account, revision: refresh.revision, loadedAt: .now, items: items)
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

struct MobileHomeResumeCard: View {
    let item: JellyfinItem
    let imageURL: URL?
    let fallbackURL: URL?
    let showsSeriesArtwork: Bool
    let onOpen: (JellyfinItem) -> Void

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.playMediaItem) private var playMediaItem

    var body: some View {
        let metrics = LayoutMetrics.current(sizeClass)
        let width = metrics.landscapeSize.width * 1.32 * dependencies.appearancePreferences.cardScale
        let shape = RoundedRectangle(cornerRadius: ArtworkCorner.radius)
        FocusableCard(opensMenuOnHold: true, action: { onOpen(item) }, exposesButtonSemantics: true) { focused in
            MediaCard(item: item, imageURL: imageURL, fallbackURL: fallbackURL, style: .landscape,
                      isFocused: focused, showsSeriesArtwork: showsSeriesArtwork,
                      presentation: .imageOnly, artworkSize: CGSize(width: width, height: width * 0.75))
        }
        .mediaContextMenu(for: item, open: onOpen)
        .overlay(alignment: .bottom) {
            controls
                .frame(minHeight: width * 0.20)
                .background {
                    Rectangle()
                        .fill(.regularMaterial)
                        .environment(\.colorScheme, .dark)
                        .overlay(.black.opacity(0.27))
                        .mask {
                            LinearGradient(stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.43)
                            ], startPoint: .top, endPoint: .bottom)
                        }
                        .allowsHitTesting(false)
                }
        }
        .clipShape(shape)
        .overlay { shape.strokeBorder(.white.opacity(0.14)).allowsHitTesting(false) }
    }

    private var controls: some View {
        let info = MobileHomeResumeInfo(item: item)
        return HStack(spacing: 6) {
            if let playMediaItem, PlayMediaItemAction.plays(item) {
                Button {
                    playMediaItem(item)
                } label: {
                    Image(systemName: "play.fill")
                        .font(.footnote.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(info.actionTitle))
            }

            if let fraction = info.fraction {
                Capsule()
                    .fill(.white.opacity(0.28))
                    .frame(width: 34, height: 4)
                    .overlay(alignment: .leading) { Capsule().fill(.white).frame(width: 34 * fraction) }
                    .accessibilityLabel(Text(fraction, format: .percent.precision(.fractionLength(0))))
            }

            if !info.details.isEmpty {
                Text(verbatim: info.details)
                    .font(.caption.monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            Spacer(minLength: 0)
            MobileHomeMediaMenu(item: item, onOpen: onOpen)
        }
        .foregroundStyle(.white)
    }
}

private struct MobileHomeResumeInfo {
    let item: JellyfinItem

    private var position: Int64 { item.userData?.playbackPositionTicks ?? 0 }
    var actionTitle: LocalizedStringResource { position > 0 ? "detail.resume" : "detail.play" }

    var fraction: Double? {
        if let fraction = ResumeIndicator.fraction(playedPercentage: item.userData?.playedPercentage,
                                                   playbackPositionTicks: position) {
            return fraction
        }
        guard position > 0, let total = item.runTimeTicks, total > 0 else { return nil }
        return min(1, Double(position) / Double(total))
    }

    var details: String {
        let episode = item.type == .episode
            ? EpisodeMetadataFormatter.seasonEpisode(season: item.parentIndexNumber, episode: item.indexNumber)
            : ""
        let duration = position > 0 ? item.resumeRemainingTicks : item.runTimeTicks
        return [episode, duration?.ticksToDurationDisplay ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: EpisodeMetadataFormatter.separator)
    }
}

private struct MobileHomeMediaMenu: View {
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
        .buttonStyle(.plain)
        .accessibilityLabel(Text("player.moreOptions"))
    }
}

struct MobileHomeAssistant: View {
    let isShown: Bool
    let revision: Int
    let loadSuggestions: () async throws -> [JellyfinItem]
    let imageURL: (JellyfinItem) -> URL?
    let onSelect: (JellyfinItem) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var isVisible = false
    @State private var suggestions: [JellyfinItem] = []
    @State private var suggestionID: String?
    @State private var requestID: UUID?
    @State private var message: LocalizedStringKey?

    private var suggestion: JellyfinItem? {
        suggestions.first { $0.originKey == suggestionID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MediaRowHeading(title: Text("home.mobile.assistant"))

            Color.clear
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                .overlay {
                    if let suggestion {
                        suggestionArtwork(suggestion)
                    } else {
                        invitation
                    }
                }
                .background {
                    let animate = suggestion == nil && isShown && isVisible && !reduceMotion && scenePhase == .active
                    TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !animate)) { context in
                        artwork(time: animate ? context.date.timeIntervalSinceReferenceDate : 0)
                    }
                    .accessibilityHidden(true)
                }
                .foregroundStyle(.white)
                .clipShape(.rect(cornerRadius: 22))
                .frame(maxWidth: 420)
                .frame(maxWidth: .infinity)
                .onScrollVisibilityChange(threshold: 0.2) { isVisible = $0 }
        }
        .task(id: requestID) {
            if let requestID { await load(requestID: requestID) }
        }
        .onChange(of: isShown) { _, shown in
            if !shown { requestID = nil }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { requestID = nil }
        }
        .onChange(of: revision) { _, _ in
            requestID = nil
            suggestions = []
            suggestionID = nil
            message = nil
        }
    }

    private var invitation: some View {
        VStack(spacing: 15) {
            Image(systemName: "sparkles")
                .font(.system(size: 38, weight: .light))
                .shadow(color: .pink.opacity(0.75), radius: 17)
                .accessibilityHidden(true)
            Text("home.mobile.assistant.prompt")
                .font(.title2.weight(.semibold))
            Text(message ?? "home.mobile.assistant.subtitle")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.82))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 260)
            if requestID != nil {
                ProgressView()
                    .tint(.white)
                    .accessibilityLabel(Text("home.mobile.assistant.loading"))
                    .frame(minHeight: 44)
            } else {
                Button {
                    message = nil
                    requestID = UUID()
                } label: {
                    assistantButtonLabel("home.mobile.assistant.action")
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 20)
        .multilineTextAlignment(.center)
    }

    private func suggestionArtwork(_ item: JellyfinItem) -> some View {
        GeometryReader { geometry in
            Button { onSelect(item) } label: {
                MediaCard(item: item, imageURL: imageURL(item), presentation: .imageOnly,
                          artworkSize: geometry.size)
            }
            .buttonStyle(.plain)
            .overlay(alignment: .bottom) {
                HStack {
                    if suggestions.count > 1 {
                        Button(action: nextSuggestion) {
                            assistantButtonLabel("home.mobile.assistant.next")
                        }
                    }
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) { suggestionID = nil }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.footnote.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .background(.black.opacity(0.55), in: Circle())
                    }
                    .accessibilityLabel(Text("common.close"))
                }
                .buttonStyle(.plain)
                .padding(18)
            }
        }
    }

    private func assistantButtonLabel(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 18)
            .frame(minHeight: 44)
            .background(suggestion == nil ? .white.opacity(0.16) : .black.opacity(0.55), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.32)) }
    }

    private func nextSuggestion() {
        guard !suggestions.isEmpty else { return }
        let index = suggestions.firstIndex { $0.originKey == suggestionID } ?? -1
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
            suggestionID = suggestions[(index + 1) % suggestions.count].originKey
        }
    }

    private func load(requestID: UUID) async {
        defer { if self.requestID == requestID { self.requestID = nil } }
        do {
            let results = try await loadSuggestions()
            guard !Task.isCancelled, self.requestID == requestID else { return }
            suggestions = results
            if results.isEmpty {
                message = "home.mobile.assistant.empty"
            } else {
                nextSuggestion()
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, self.requestID == requestID else { return }
            message = "home.mobile.assistant.failed"
        }
    }

    private func artwork(time: TimeInterval) -> some View {
        let pink = MobileAssistantPalette.pink
        let violet = MobileAssistantPalette.violet
        let blue = MobileAssistantPalette.blue
        let phase = time * 0.47
        return ZStack {
            Color(red: 0.20, green: 0.12, blue: 0.35)
            RadialGradient(colors: [pink.opacity(0.88), .clear],
                           center: UnitPoint(x: 0.17 + 0.14 * sin(phase), y: 0.26 + 0.10 * cos(phase)),
                           startRadius: 10, endRadius: 235)
            RadialGradient(colors: [violet.opacity(0.85), .clear],
                           center: UnitPoint(x: 0.91 + 0.12 * cos(phase), y: 0.31 + 0.14 * sin(phase)),
                           startRadius: 20, endRadius: 245)
            RadialGradient(colors: [blue.opacity(0.66), .clear],
                           center: UnitPoint(x: 0.35 + 0.22 * sin(phase), y: 0.95),
                           startRadius: 0, endRadius: 200)
            Color.black.opacity(0.20)
            Canvas { context, size in
                for index in 0..<28 {
                    let wave = phase + Double(index) * 1.61
                    let unitX = Double((index * 37 + 13) % 97) / 97
                    let unitY = Double((index * 53 + 9) % 101) / 101
                    let x = size.width * unitX + 8 * sin(wave)
                    let y = size.height * unitY + 7 * cos(wave)
                    let radius = 0.8 + Double(index % 5) * 0.39
                    let opacity = 0.13 + 0.50 * (0.5 + 0.5 * sin(wave * 2))

                    if index.isMultiple(of: 5) {
                        let star = Path { path in
                            path.move(to: CGPoint(x: x, y: y - radius * 2))
                            path.addQuadCurve(to: CGPoint(x: x + radius * 1.6, y: y), control: CGPoint(x: x + radius * 0.24, y: y - radius * 0.22))
                            path.addQuadCurve(to: CGPoint(x: x, y: y + radius * 2), control: CGPoint(x: x + radius * 0.24, y: y + radius * 0.22))
                            path.addQuadCurve(to: CGPoint(x: x - radius * 1.6, y: y), control: CGPoint(x: x - radius * 0.24, y: y + radius * 0.22))
                            path.addQuadCurve(to: CGPoint(x: x, y: y - radius * 2), control: CGPoint(x: x - radius * 0.24, y: y - radius * 0.22))
                        }
                        context.fill(star, with: .color(.white.opacity(opacity)))
                    } else {
                        let dot = Path(ellipseIn: CGRect(x: x, y: y, width: radius, height: radius))
                        context.fill(dot, with: .color(.white.opacity(opacity)))
                    }
                }
            }
        }
    }
}

struct MobileHomeMediaPage: View {
    let section: MobileHomeSection
    let emptyMessage: LocalizedStringKey
    let items: [JellyfinItem]
    let cardStyle: MediaCardStyle
    let imageURL: (JellyfinItem) -> URL?
    var fallbackURL: ((JellyfinItem) -> URL?)? = nil
    var showsSeriesArtwork = false
    var loadItems: (() async -> [JellyfinItem]?)? = nil

    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var expandedItems: [JellyfinItem]?
    @State private var finishedLoading = false
    @State private var selectedItem: JellyfinItem?
    @State private var playItem: JellyfinItem?
    @State private var playFromBeginning = false
    @State private var query = ""

    var body: some View {
        let shownItems = expandedItems ?? items
        let isLoading = shownItems.isEmpty && loadItems != nil && !finishedLoading
        let showsMediaList = section == .continueWatching || section == .recentlyWatched
        Group {
            if isLoading {
                if showsMediaList {
                    MobileBrowsePage(title: Text(section.title)) {
                        MobileLoadingRows().padding(.horizontal, LayoutMetrics.current(sizeClass).rowInset)
                    }
                } else {
                    MobileHomeArtworkGrid(title: Text(section.title), style: cardStyle, isLoading: true) { _ in
                        EmptyView()
                    }
                }
            } else if shownItems.isEmpty {
                MobileBrowsePage(title: Text(section.title)) {
                    ContentUnavailableView {
                        Label(section.title, systemImage: "film.stack")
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
        .detailCover(item: $selectedItem) { DetailRouterView(item: $0) }
        .detailCover(item: $playItem) {
            DetailRouterView(item: $0, autoPlay: true, autoPlayFromBeginning: playFromBeginning)
        }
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
        return MobileBrowsePage(title: Text(section.title), search: showsSearch ? $query : nil) {
            if filtered.isEmpty {
                ContentUnavailableView.search(text: search)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(filtered, id: \.originKey) { item in
                        MobileBrowseMediaRow(item: item, imageURL: imageURL(item), fallbackURL: fallbackURL?(item),
                                             showsSeriesArtwork: showsSeriesArtwork, showsResumeDetails: !showsSearch,
                                             onOpen: { selectedItem = $0 })
                            .contextMenu {
                                if showsSearch {
                                    MediaContextMenu(item: item, open: { selectedItem = $0 })
                                }
                            }
                    }
                }
                .padding(.horizontal, LayoutMetrics.current(sizeClass).rowInset)
            }
        }
    }

    private func artworkGrid(_ items: [JellyfinItem]) -> some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = matchingItems(items, search: search)
        return MobileHomeArtworkGrid(title: Text(section.title), style: cardStyle, search: $query,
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
        let width: CGFloat = sizeClass == .compact ? 86 : 114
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
                Button { onOpen(item) } label: {
                    HStack(spacing: 12) {
                        artwork(size: thumbnailSize)
                        caption(font: .headline)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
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

    private func artwork(size: CGSize, style: MediaCardStyle = .landscape) -> some View {
        MediaCard(item: item, imageURL: imageURL, fallbackURL: fallbackURL,
                  style: style, showsSeriesArtwork: showsSeriesArtwork, presentation: .imageOnly,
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
            let info = MobileHomeResumeInfo(item: item)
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
            let spacing: CGFloat = compact ? 14 : 18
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
                              emptyQuery: requests.isEmpty && !search.isEmpty ? search : nil, action: action) { size in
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
    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    @State private var viewModel: CatalogViewModel?
    @State private var revision = 0

    private var userID: Int? {
        guard SeerrSurfacePolicy.browsingEnabled(appState: appState, appearance: dependencies.appearancePreferences)
        else { return nil }
        return dependencies.myRequestsSeerrUserID
    }

    var body: some View {
        Group {
            if userID == nil {
                MobileBrowsePage(title: Text("home.mobile.requests")) {
                    ContentUnavailableView {
                        Label("home.mobile.requests", systemImage: "tray")
                    } description: {
                        Text("home.mobile.requests.connect")
                    }
                }
            } else if let viewModel {
                CatalogMyRequestsView(viewModel: viewModel, showsArtworkGrid: true, artworkTitle: "home.mobile.requests",
                                      opensLibraryDetail: true)
            } else {
                MobileHomeArtworkGrid(title: Text("home.mobile.requests"), style: .poster, isLoading: true) { _ in
                    EmptyView()
                }
            }
        }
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
