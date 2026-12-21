import SwiftUI
import UIKit

/// Markers and chapters belong to the source timeline. The estimate affects
/// Back only, never the watched threshold, the saved position or autoplay.
enum TVPostPlayPolicy {
    static func isInCredits(
        type: ItemType, outro: MediaSegment?, sourceTime: Double, position: Double, duration: Double,
        chapters: [ChapterInfo] = []
    ) -> Bool {
        guard type == .movie || type == .episode, sourceTime.isFinite, sourceTime > 0 else { return false }
        if let outro, outro.startSeconds > 0 {
            return sourceTime >= outro.startSeconds &&
                (outro.endSeconds <= outro.startSeconds || sourceTime < outro.endSeconds)
        }
        // A following chapter may be a post-credits scene. Use the same sorted
        // chapter list as the player instead of extending the credits over it.
        if let index = chapters.lastIndex(where: isClosingCredits) {
            let next = chapters.index(after: index)
            return sourceTime >= chapters[index].startSeconds &&
                (next == chapters.endIndex || sourceTime < chapters[next].startSeconds)
        }

        let minimum = NextEpisodePolicy.fallbackWindowSeconds
        guard duration.isFinite, duration > minimum * 2,
              position > 0, position < duration else { return false }
        // A 25-minute animated feature may have four minutes of closing credits.
        let window = type == .movie ? min(600, duration * 0.20) : min(180, duration * 0.10)
        return duration - position < max(minimum, window)
    }

    private static func isClosingCredits(_ chapter: ChapterInfo) -> Bool {
        guard chapter.startSeconds > 0, let name = chapter.name else { return false }
        let title = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return ["титры", "финальные титры", "заключительные титры", "конечные титры",
                "credits", "end credits", "closing credits", "end titles"].contains(title)
    }

    static func recommendations(_ items: [JellyfinItem], for item: JellyfinItem, serverID: String) -> [JellyfinItem] {
        var seen = Set([item.id, item.seriesId].compactMap { $0 })
        return items.compactMap { candidate in
            guard candidate.type == .movie || candidate.type == .series,
                  !candidate.isVirtual, !candidate.id.isEmpty,
                  candidate.serverID == nil || candidate.serverID == serverID,
                  seen.insert(candidate.id).inserted else { return nil }
            return candidate.stamped(serverID: serverID)
        }
    }

    /// A missing reviews plugin can fall back to Jellyfin's private stars.
    /// A failed check or an existing score must never open a second picker.
    @MainActor
    static func shouldAskForRating(of title: JellyfinItem, editor: DetailReviewsModel?) async -> Bool {
        guard title.type == .movie || title.type == .series else { return false }
        let status = PersonalReviewStatus(own: nil, serverScore: nil, privateScore: title.userData?.rating)
        guard status.score == nil, !Task.isCancelled else { return false }
        guard let editor else { return true }
        if await editor.prepareRatingPrompt(privateScore: nil) { return true }
        return editor.phase == .unavailable && !Task.isCancelled
    }
}

/// Captured at launch. A title in a combined Home can belong to a secondary session.
struct TVPostPlaySource {
    let serverID: String
    let items: JellyfinItemServiceProtocol
    let images: JellyfinImageService
    let session: ServerSession
    let profile: ProfileKey
    let dependencies: DependencyContainer
    let appState: AppState
    let claimRating: @MainActor () -> Void
    let isCurrent: @MainActor () -> Bool
    let openDetail: @MainActor (String) -> Void
}

/// Remember the first choice while the editor is loading or being dismissed.
/// A second remote press must never replace a selected recommendation.
struct TVPostPlayDeparture {
    enum Stage { case browsing, waiting, rating, leaving }
    private(set) var stage: Stage = .browsing
    private(set) var destination: JellyfinItem?

    mutating func begin(opening item: JellyfinItem?) -> Bool {
        guard stage == .browsing else { return false }
        destination = item
        stage = .waiting
        return true
    }

    mutating func presentRating() -> Bool {
        guard stage == .waiting else { return false }
        stage = .rating
        return true
    }

    mutating func finish() -> Bool {
        guard stage == .waiting || stage == .rating else { return false }
        stage = .leaving
        return true
    }
}

struct TVPostPlayLayout {
    let canvas: CGRect
    var unit: CGFloat { canvas.width / 1920 }
    var corner: CGFloat { 24 * unit }
    var video: CGRect {
        CGRect(x: 90 * unit, y: 68 * unit, width: canvas.width / 2, height: canvas.height / 2)
    }
    var transform: CGAffineTransform {
        CGAffineTransform(a: 0.5, b: 0, c: 0, d: 0.5, tx: video.midX - canvas.midX, ty: video.midY - canvas.midY)
    }
}

extension UIWindow {
    /// Keep the last composited frame on screen while the engine releases the
    /// surface. The return page is mounted only after UIKit dismisses the player.
    func holdPlaybackFrame() -> (() -> Void)? {
        guard !UIAccessibility.isReduceMotionEnabled,
              let frame = snapshotView(afterScreenUpdates: false) else { return nil }
        frame.frame = bounds
        frame.isUserInteractionEnabled = false
        frame.accessibilityElementsHidden = true
        addSubview(frame)
        return {
            DispatchQueue.main.async {
                UIView.animate(withDuration: 0.34, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
                    frame.alpha = 0
                } completion: { _ in
                    frame.removeFromSuperview()
                }
            }
        }
    }
}

/// The presentation is transparent where the original player is visible. Both backends
/// stay mounted on their original surface, including when returning to full screen.
@MainActor
final class TVPostPlayController: UIHostingController<TVPostPlayView> {
    private let aperture = CAShapeLayer()
    private var isExpanding = false

    func reveal(over host: PlayerHostController) {
        modalPresentationStyle = .overFullScreen
        view.backgroundColor = .clear
        view.alpha = 0
        host.present(self, animated: false) { [weak self, weak host] in
            guard let self, let host, !rootView.finished else { return }
            transition(host, shrinking: true)
        }
    }

    /// The playing surface goes terminal at EOF. Keep the row and its focus,
    /// replacing the opening with still artwork instead of exposing a black frame.
    func finish() -> Bool {
        guard !isExpanding, !isBeingDismissed else { return false }
        guard !rootView.finished else { return true }
        let reveal = view.window?.holdPlaybackFrame()
        rootView.finished = true
        view.layer.mask = nil
        view.alpha = 1
        reveal?()
        return true
    }

    func expand(_ host: PlayerHostController) {
        guard !isExpanding, !isBeingDismissed else { return }
        // With autoplay disabled the next episode can be selected after EOF.
        if rootView.finished {
            guard host.viewModel.item.id != rootView.item.id else { return }
            rootView.finished = false
        }
        isExpanding = true
        transition(host, shrinking: false)
    }

    private func transition(_ host: PlayerHostController, shrinking: Bool) {
        let layout = rootView.layout
        let duration = UIAccessibility.isReduceMotionEnabled ? 0 : 0.46
        func path(_ compact: Bool) -> CGPath {
            let frame = compact ? layout.video : layout.canvas
            let outer = UIBezierPath(rect: layout.canvas)
            outer.append(UIBezierPath(roundedRect: frame, cornerRadius: compact ? layout.corner : 0.01))
            return outer.cgPath
        }
        let start = aperture.presentation()?.path ?? path(!shrinking)
        let end = path(shrinking)
        aperture.fillRule = .evenOdd
        aperture.frame = layout.canvas
        aperture.path = end
        view.layer.mask = aperture
        let animation = CABasicAnimation(keyPath: "path")
        animation.fromValue = start
        animation.toValue = end
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        animation.duration = duration
        aperture.add(animation, forKey: "postPlay")

        UIView.animate(withDuration: duration, delay: 0,
                       options: [.beginFromCurrentState, .curveEaseInOut, .allowUserInteraction]) {
            host.view.transform = shrinking ? layout.transform : .identity
            host.overlayHostingView?.alpha = shrinking ? 0 : 1
            self.view.alpha = shrinking ? 1 : 0
        } completion: { [weak self] _ in
            guard let self, !shrinking, !isBeingDismissed else { return }
            dismiss(animated: false)
        }
    }
}

struct TVPostPlayView: View {
    let model: PlayerViewModel
    let source: TVPostPlaySource
    let theme: ResolvedAppearanceTheme
    let layout: TVPostPlayLayout
    let item: JellyfinItem
    let expand: () -> Void
    let stop: () -> Void
    let leave: (JellyfinItem?) -> Void
    var finished = false

    @State private var details: JellyfinItem?
    @State private var titles: [JellyfinItem] = []
    @State private var loadFailed = false
    @State private var retry = 0
    @State private var departure = TVPostPlayDeparture()
    @State private var ratingReady = false
    @State private var ratingTitle: JellyfinItem?
    @State private var reviews: DetailReviewsModel?
    @State private var showingRating = false
    @FocusState private var videoFocused: Bool
    @Namespace private var focusSpace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var artwork: JellyfinItem { details ?? item }
    private var backdrop: URL? {
        if item.type == .episode { return source.images.seriesArtworkURL(for: artwork) }
        guard !model.spoilerPolicy.isHidden(item, surface: .artwork) else { return nil }
        return source.images.backdropURL(for: artwork, maxWidth: 1280) ?? source.images.posterURL(for: artwork)
    }

    var body: some View {
        let unit = layout.unit
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 64 * unit) {
                video
                information
            }
            .frame(height: layout.video.height)
            .padding(.horizontal, layout.video.minX)
            .padding(.top, layout.video.minY)
            .focusSection()

            suggestions.padding(.top, 44 * unit)
            Spacer(minLength: 0)
        }
        .frame(width: layout.canvas.width, height: layout.canvas.height, alignment: .topLeading)
        .background { background }
        .ignoresSafeArea()
        .focusScope(focusSpace)
        .preferredColorScheme(.dark)
        .environment(\.appearanceTheme, theme)
        .disabled(departure.stage != .browsing)
        .overlay {
            if departure.stage == .waiting {
                ProgressView().padding(28).background(.regularMaterial, in: Circle())
            }
        }
        .onExitCommand {
            if departure.stage == .waiting { finishExit() }
            else { requestExit() }
        }
        .onPlayPauseCommand {
            if departure.stage == .browsing, !finished, !model.isTearingDown { model.togglePlayPause() }
        }
        .menuPresentation(isPresented: $showingRating, panel: .plain, onDismiss: finishExit) {
            ratingSheet
                .environment(\.dependencies, source.dependencies)
                .environment(\.appState, source.appState)
                .environment(\.serverSession, source.session)
        }
        .onChange(of: source.isCurrent()) { _, current in
            guard !current else { return }
            if showingRating { showingRating = false } else { leave(nil) }
        }
        .onChange(of: model.item.id) { _, id in if id != item.id { expand() } }
        .onChange(of: model.errorMessage) { _, error in if error != nil { expand() } }
        .task {
            await loadDetails()
            if !Task.isCancelled { await prepareRating() }
        }
        .task(id: retry) { await loadRecommendations() }
        .task(id: departure.stage) {
            guard departure.stage == .waiting else { return }
            // A stalled server must not trap Back or lose the selected title.
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled, departure.stage == .waiting { finishExit() }
        }
    }

    private func requestExit(opening title: JellyfinItem? = nil) {
        guard model.item.id == item.id, departure.begin(opening: title) else { return }
        // A direct exit dissolves the playing picture straight into the destination.
        // Only replace it with still art if we're staying here to wait or rate.
        if ratingReady { continueExit() } else if !finished { stop() }
    }

    private func continueExit() {
        guard departure.stage == .waiting else { return }
        guard source.isCurrent(), model.preferences.askForRatingAfterMovie, ratingTitle != nil else {
            finishExit()
            return
        }
        if departure.presentRating() {
            if !finished { stop() }
            showingRating = true
        }
    }

    private func finishExit() {
        guard departure.finish() else { return }
        leave(source.isCurrent() ? departure.destination : nil)
    }

    @ViewBuilder private var ratingSheet: some View {
        if let title = ratingTitle {
            if let reviews {
                DetailReviewsSheet(model: reviews, item: title, serverID: source.serverID, refreshOnOpen: false)
            } else {
                RatingPickerSheet(rating: title.userData?.rating, tintColor: .yellow, title: title.name) { value in
                    Task { @MainActor in
                        guard source.isCurrent() else { return }
                        try? await source.items.setRating(userID: source.profile.userID, itemID: title.id, rating: value)
                    }
                }
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 36))
                .padding(80)
            }
        }
    }

    private func prepareRating() async {
        defer {
            if !Task.isCancelled {
                ratingReady = true
                continueExit()
            }
        }
        guard model.preferences.askForRatingAfterMovie, source.isCurrent(),
              !source.session.isActive || !source.appState.serverReachability.isFailure else { return }
        let title: JellyfinItem
        if item.type == .episode {
            guard let series = await SeriesRatingAfterPlayback.lastAvailableSeries(
                for: item, session: source.session, user: source.profile.userID, isCurrent: source.isCurrent
            ) else { return }
            title = series.stamped(serverID: source.serverID)
        } else {
            // Some library rows do not carry UserData. Never discard a known
            // private score when the artwork request returns fewer fields.
            title = item.userData?.rating == nil ? artwork : item
        }
        guard !Task.isCancelled, source.isCurrent() else { return }
        let editor = JellyfinEnhancedReviewKey(title).map { key in
            DetailReviewsModel(key: key, session: source.session, profile: source.profile, appState: source.appState)
        }
        guard await TVPostPlayPolicy.shouldAskForRating(of: title, editor: editor),
              !Task.isCancelled, source.isCurrent() else { return }
        if let editor, editor.hasReviewPanel { reviews = editor }
        ratingTitle = title
    }

    private var background: some View {
        ZStack {
            Color.black
            AsyncCachedImage(url: backdrop) { image in
                image.resizable().scaledToFill()
            } placeholder: { Color(white: 0.17) }
            .frame(width: layout.canvas.width, height: layout.canvas.height)
            .clipped()
            .blur(radius: 66 * layout.unit, opaque: true)
            .overlay(.black.opacity(0.52))
            LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .center, endPoint: .bottom)
        }
    }

    private var video: some View {
        let action: () -> Void = finished ? { requestExit() } : expand
        return ZStack {
            Color.black
            if finished {
                AsyncCachedImage(url: backdrop) { image in
                    image.resizable().scaledToFill()
                } placeholder: { Color(white: 0.14) }
                .overlay(.black.opacity(0.45))
                if departure.stage == .browsing {
                    Label("detail.markWatched", systemImage: "checkmark.circle.fill")
                        .font(.headline)
                }
            }
        }
        .frame(width: layout.video.width, height: layout.video.height)
        .clipShape(RoundedRectangle(cornerRadius: layout.corner))
        // The video lives on a separate surface. Draw outside its aperture so
        // focus never crops or resizes the picture, even on a bright frame.
        .overlay {
            let width = 5 * layout.unit
            RoundedRectangle(cornerRadius: layout.corner + width / 2, style: .circular)
                .stroke(LinearGradient(colors: [.white, .white.opacity(0.60), .white.opacity(0.95)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: width)
                .padding(-width / 2)
                .shadow(color: .black.opacity(0.85), radius: 3 * layout.unit)
                .shadow(color: .white.opacity(0.52), radius: 19 * layout.unit)
                .opacity(videoFocused ? 1 : 0)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: videoFocused)
                .allowsHitTesting(false)
        }
        .contentShape(.rect)
        .focusableSurface()
        .focused($videoFocused)
        .stableTap(isFocused: videoFocused, perform: action)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { action() }
        .prefersDefaultFocus(true, in: focusSpace)
        .accessibilityLabel(finished ? Text("common.back") : Text("player.mini.expand"))
        .accessibilityIdentifier("postPlay.video")
    }

    private var information: some View {
        let lines = PlayerTitleLines(item: artwork, spoilerPolicy: model.spoilerPolicy)
        let runtime = artwork.runTimeTicks.flatMap { $0 > 0 ? $0.ticksToDurationDisplay : nil }
        let metadata = [lines.subtitle, runtime].compactMap { $0 }.joined(separator: "  ·  ")
        let unit = layout.unit
        return VStack(alignment: .leading, spacing: 18 * unit) {
            Text(verbatim: lines.header)
                .font(.system(size: 60 * unit, weight: .bold))
                .lineLimit(2).minimumScaleFactor(0.7)
                .layoutPriority(2)
            HStack(spacing: 12 * unit) {
                if !finished && !model.isPlaying {
                    Image(systemName: "pause.fill")
                }
                if !metadata.isEmpty { Text(verbatim: metadata).lineLimit(2) }
            }
            .font(.system(size: 28 * unit, weight: .semibold))
            .foregroundStyle(.secondary)
            .layoutPriority(1)
            if !model.spoilerPolicy.isHidden(item, surface: .text),
               let overview = artwork.overview, !overview.isEmpty {
                Text(verbatim: overview)
                    .font(.system(size: 29 * unit))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineSpacing(4 * unit)
                    .lineLimit(6)
            }
            if let next = model.nextEpisode {
                GlassActionButton(title: next.type == .episode ? "player.nextEpisode" : "player.upNext",
                                  systemImage: "play.fill", isProminent: true, artworkGlass: .play) {
                    Task { await model.playNextEpisode() }
                }
                .accessibilityIdentifier("postPlay.next")
                .padding(.top, 14 * unit)
                .layoutPriority(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var suggestions: some View {
        let unit = layout.unit
        if !titles.isEmpty {
            VStack(alignment: .leading, spacing: 23 * unit) {
                Text("detail.similar")
                    .font(.system(size: 37 * unit, weight: .bold))
                    .padding(.leading, layout.video.minX)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 26 * unit) {
                        ForEach(titles) { title in
                            FocusableCard(action: { requestExit(opening: title) }, exposesButtonSemantics: true) { focused in
                                MediaCard(item: title, imageURL: source.images.posterURL(for: title),
                                          isFocused: focused, presentation: .imageOnly,
                                          artworkSize: CGSize(width: 192 * unit, height: 288 * unit))
                            }
                            .accessibilityIdentifier("postPlay.suggestion")
                        }
                    }
                    .scrollTargetLayout()
                }
                .contentMargins(.horizontal, layout.video.minX, for: .scrollContent)
                .scrollClipDisabled()
                .frame(height: 288 * unit)
                .focusSection()
            }
        } else if loadFailed {
            GlassActionButton(title: "common.retry", systemImage: "arrow.clockwise", artworkGlass: .labeled) {
                retry += 1
            }
            .padding(.leading, layout.video.minX)
        }
    }

    private func loadDetails() async {
        guard item.overview?.isEmpty != false || (item.type == .movie && item.userData == nil), source.isCurrent(),
              let detail = try? await source.items.getItemDetail(userID: model.userID, itemID: item.id),
              !Task.isCancelled, source.isCurrent(), detail.id == item.id else { return }
        details = detail.stamped(serverID: source.serverID)
    }

    private func loadRecommendations() async {
        guard source.isCurrent() else { return }
        let parent = item.type == .episode ? item.seriesId ?? item.id : item.id
        do {
            let response = try await source.items.getSimilarItems(itemID: parent, userID: model.userID, limit: 20)
            guard !Task.isCancelled, source.isCurrent() else { return }
            titles = TVPostPlayPolicy.recommendations(response.items, for: item, serverID: source.serverID)
            loadFailed = false
        } catch {
            if !Task.isCancelled, source.isCurrent() { loadFailed = true }
        }
    }
}
