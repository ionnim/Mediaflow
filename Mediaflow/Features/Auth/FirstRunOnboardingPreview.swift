import AVFoundation
import SwiftUI

enum FirstRunFeature {
    case recommendations, reviews, sound, channels

    static var isPhone: Bool {
        #if os(iOS)
        PlaybackHaptics.isPhone
        #else
        false
        #endif
    }

    var exampleDescription: LocalizedStringKey {
        switch self {
        case .recommendations: "firstRun.preview.assistant.description"
        case .reviews: "firstRun.preview.reviews.description"
        case .sound: "firstRun.preview.sound.description"
        case .channels: "firstRun.preview.channels.description"
        }
    }
}

/// A noninteractive sample of the app. Only the surrounding page participates in navigation.
/// The descriptions stay stable for VoiceOver while the examples change underneath.
struct FirstRunOnboardingPreview: View {
    let feature: FirstRunFeature
    let hapticStrength: PlaybackHapticStrength
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    #if os(tvOS)
    fileprivate static let width: CGFloat = 890
    #elseif os(macOS)
    fileprivate static let width: CGFloat = 448
    #else
    fileprivate static let width: CGFloat = 500
    #endif

    var body: some View {
        GeometryReader { area in
            example
                .frame(width: Self.width, height: Self.width * 0.75)
                .dynamicTypeSize(.large)
                .scaleEffect(area.size.width / Self.width, anchor: .topLeading)
                .frame(width: area.size.width, height: area.size.height, alignment: .topLeading)
        }
        .aspectRatio(4.0 / 3, contentMode: .fit)
        .environment(\.layoutDirection, .leftToRight)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(feature.exampleDescription))
        .accessibilityAddTraits(.isImage)
    }

    @ViewBuilder private var example: some View {
        let animates = !reduceMotion && scenePhase == .active
        switch feature {
        case .recommendations: AssistantExample(animates: animates)
        case .reviews: ReviewsExample(animates: animates)
        case .sound: SoundExample(animates: animates, hapticStrength: hapticStrength)
        case .channels: ChannelsExample(animates: animates)
        }
    }
}

/// The same local library supplies the assistant, the feed and the guide.
enum FirstRunFilm: CaseIterable {
    case interstellar, grandBudapest, dune, soul, inception, wildRobot, martian

    var title: String.LocalizationValue {
        switch self {
        case .interstellar: "firstRun.preview.interstellar"
        case .grandBudapest: "firstRun.preview.grandBudapest"
        case .dune: "firstRun.preview.dune"
        case .soul: "firstRun.preview.soul"
        case .inception: "firstRun.preview.inception"
        case .wildRobot: "firstRun.preview.wildRobot"
        case .martian: "firstRun.preview.martian"
        }
    }

    var images: (poster: ImageResource, backdrop: ImageResource) {
        switch self {
        case .interstellar: (.firstRunMovieInterstellarPoster, .firstRunMovieInterstellarBackdrop)
        case .grandBudapest: (.firstRunMovieGrandBudapestPoster, .firstRunMovieGrandBudapestBackdrop)
        case .dune: (.firstRunMovieDunePoster, .firstRunMovieDuneBackdrop)
        case .soul: (.firstRunMovieSoulPoster, .firstRunMovieSoulBackdrop)
        case .inception: (.firstRunMovieInceptionPoster, .firstRunMovieInceptionBackdrop)
        case .wildRobot: (.firstRunMovieWildRobotPoster, .firstRunMovieWildRobotBackdrop)
        case .martian: (.firstRunMovieMartianPoster, .firstRunMovieMartianBackdrop)
        }
    }

    var review: (author: String.LocalizationValue, score: Double, text: LocalizedStringKey) {
        switch self {
        case .interstellar: ("firstRun.preview.interstellar.author", 9.5, "firstRun.preview.interstellar.review")
        case .grandBudapest: ("firstRun.preview.grandBudapest.author", 9, "firstRun.preview.grandBudapest.review")
        case .dune: ("firstRun.preview.dune.author", 8.5, "firstRun.preview.dune.review")
        case .soul: ("firstRun.preview.soul.author", 10, "firstRun.preview.soul.review")
        case .inception: ("firstRun.preview.inception.author", 9, "firstRun.preview.inception.review")
        case .wildRobot: ("firstRun.preview.wildRobot.author", 9.5, "firstRun.preview.wildRobot.review")
        case .martian: ("firstRun.preview.martian.author", 8, "firstRun.preview.martian.review")
        }
    }

    fileprivate var artwork: some View {
        Color.clear.overlay {
            Image(images.backdrop).resizable().scaledToFill()
        }
        .clipped()
        .overlay(alignment: .topTrailing) {
            GeometryReader { area in
                let width = area.size.height * 0.33
                Image(images.poster)
                    .resizable().scaledToFit()
                    .frame(width: width)
                    .clipShape(.rect(cornerRadius: width * 0.08))
                    .overlay { RoundedRectangle(cornerRadius: width * 0.08).strokeBorder(.white.opacity(0.35)) }
                    .shadow(color: .black.opacity(0.45), radius: 6, y: 3)
                    .padding(width * 0.16)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }
}

private struct AssistantExample: View {
    let animates: Bool
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase = Phase.invitation

    private enum Suggestion: CaseIterable {
        case interstellar, martian, inception

        var details: (film: FirstRunFilm, minutes: Int, synopsis: String.LocalizationValue) {
            switch self {
            case .interstellar: (.interstellar, 169, "firstRun.preview.interstellar.synopsis")
            case .martian: (.martian, 141, "firstRun.preview.martian.synopsis")
            case .inception: (.inception, 148, "firstRun.preview.inception.synopsis")
            }
        }
    }

    private enum Phase: Equatable {
        case invitation, pressingFind, searching
        case result(Suggestion, pressingSimilar: Bool = false)
    }

    private var film: Suggestion? {
        if reduceMotion { return .interstellar }
        if case .result(let film, _) = phase { return film }
        return nil
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                #if os(macOS)
                Text("firstRun.preview.assistant.platforms").font(.headline)
                #else
                Text("home.mobile.assistant").font(.title2.bold())
                Spacer()
                Label("home.mobile.assistant.viewing.mood", systemImage: "slider.horizontal.3")
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .glassEffect(.regular, in: .capsule)
                #endif
            }
            GeometryReader { area in
                ZStack {
                    HomeAssistantArtwork(animates: animates && film == nil)
                    if let film {
                        suggestion(film, size: area.size).id(film)
                    } else {
                        HomeAssistantInvitation(isSearching: phase == .searching, animates: animates, spacing: 12) {
                            if phase != .searching {
                                HomeAssistantFindLabel(title: "home.mobile.assistant.action")
                                    .simulatedPress(phase == .pressingFind)
                            }
                        }
                    }
                }
                .foregroundStyle(.white)
                .clipShape(.rect(cornerRadius: 22))
            }
            if let film {
                reactions(pressingSimilar: phase == .result(film, pressingSimilar: true))
            }
        }
        .task(id: animates) {
            guard animates else { return }
            phase = .invitation
            do {
                while !Task.isCancelled {
                    try await advance(to: .pressingFind, after: 1.6)
                    try await advance(to: .searching, after: 0.24)
                    for film in Suggestion.allCases {
                        try await advance(to: .result(film), after: film == .interstellar ? 1.1 : 0.3)
                        if film != Suggestion.allCases.last {
                            try await advance(to: .result(film, pressingSimilar: true), after: 4.2)
                        }
                    }
                    try await advance(to: .invitation, after: 4.5)
                }
            } catch { /* Leaving this slide cancels the demo. */ }
        }
    }

    private func advance(to next: Phase, after seconds: Double) async throws {
        try await Task.sleep(for: .seconds(seconds))
        withAnimation(.easeInOut(duration: seconds < 1 ? 0.32 : 0.21)) { phase = next }
    }

    private func suggestion(_ suggestion: Suggestion, size: CGSize) -> some View {
        let (film, minutes, synopsis) = suggestion.details
        return film.artwork.overlay {
            HomeAssistantSuggestionDetails(
                synopsis: String(localized: synopsis, locale: locale),
                runtime: TimeInterval(minutes * 60).durationDisplay(locale: locale), size: size
            ) {
                Text(verbatim: String(localized: film.title, locale: locale))
                    .font(.title2.bold()).lineLimit(2)
            }
        }
    }

    private func reactions(pressingSimilar: Bool) -> some View {
        HStack(spacing: 6) {
            HomeAssistantReactionLabel(isLike: true, height: 54)
                .glassEffect(.regular, in: .capsule)
                .simulatedPress(pressingSimilar)
            HomeAssistantReactionLabel(isLike: false, height: 54)
                .glassEffect(.regular, in: .capsule)
            ForEach(["info", "bookmark", "xmark"], id: \.self) { icon in
                Image(systemName: icon)
                    .font(.footnote.weight(.semibold))
                    .frame(width: 46, height: 54)
                    .glassEffect(.regular, in: .capsule)
            }
        }
        .font(.subheadline)
    }
}

private extension View {
    func simulatedPress(_ pressed: Bool) -> some View {
        overlay {
            Capsule().fill(.primary.opacity(pressed ? 0.3 : 0))
        }
        .scaleEffect(pressed ? 0.90 : 1)
    }
}

private struct ReviewsExample: View {
    let animates: Bool
    @Environment(\.locale) private var locale
    @State private var first = 0

    var body: some View {
        GeometryReader { area in
            VStack(spacing: 14) {
                // Keep the incoming card mounted so it scrolls into place without a crossfade.
                ForEach(first...first + 1, id: \.self) { position in
                    let films = FirstRunFilm.allCases
                    review(films[position % films.count])
                        .transition(.asymmetric(insertion: .move(edge: .bottom), removal: .move(edge: .top)))
                }
            }
            .frame(width: area.size.width * 0.78)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: area.size.width, height: area.size.height, alignment: .top)
            .mask {
                LinearGradient(stops: [
                    .init(color: .black, location: 0.89),
                    .init(color: .clear, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
        }
        .task(id: animates) {
            guard animates else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                withAnimation(.easeInOut(duration: 0.85)) { first += 1 }
            }
        }
    }

    private func review(_ film: FirstRunFilm) -> some View {
        let (author, score, text) = film.review
        return ReviewFeedCard {
            ReviewAuthorLine(name: String(localized: author, locale: locale), date: .now, score: score, avatarURL: nil,
                             graphicScale: FirstRunOnboardingPreview.width / 500)
            film.artwork.reviewedArtwork(name: String(localized: film.title, locale: locale), showsChevron: true)
            Text(text).font(.callout)
        }
        .background(.regularMaterial, in: .rect(cornerRadius: 18))
    }
}

/// The graph and the iPhone haptic track share the same 30 fps edit of Artemis I.
nonisolated struct FirstRunSoundCue: Sendable {
    static let framesPerSecond = 30.0
    static let frameCount = 240
    static let duration = Double(frameCount) / framesPerSecond
    static let framesPerSample = 4

    let frame: Int
    let peak: Int
    let title: LocalizedStringResource
    let sensation: LocalizedStringResource
    let levels: [Float]

    var time: Double { time(at: peak) }

    func frame(at sample: Int) -> Int { frame + (sample - peak) * Self.framesPerSample }
    func time(at sample: Int) -> Double { Double(frame(at: sample)) / Self.framesPerSecond }

    static let ignition = Self(
        frame: 38, peak: 9, title: "firstRun.preview.ignition", sensation: "firstRun.preview.ignition.haptics",
        levels: [0.18, 0.32, 0.43, 0.38, 0.47, 0.42, 0.64, 0.49, 0.54, 0.91, 0.58, 0.52, 0.76, 0.56, 0.61, 0.72, 0.59, 0.69, 0.63]
    )
    static let engines = Self(
        frame: 122, peak: 10, title: "firstRun.preview.engines", sensation: "firstRun.preview.engines.haptics",
        levels: [0.71, 0.64, 0.76, 0.68, 0.82, 0.73, 0.86, 0.79, 0.91, 0.48, 1, 0.96, 0.89, 0.97, 0.9, 0.96, 0.88, 0.98, 0.93]
    )
    static let liftoff = Self(
        frame: 200, peak: 9, title: "firstRun.preview.liftoff", sensation: "firstRun.preview.liftoff.haptics",
        levels: [0.9, 0.84, 0.93, 0.86, 0.96, 0.89, 0.98, 0.83, 0.54, 1, 0.98, 0.92, 0.99, 0.94, 1, 0.92, 0.98, 0.82, 0.42]
    )
    static let scene = [ignition, engines, liftoff]
    static let samples = scene.flatMap { cue in
        cue.levels.indices.map { (frame: cue.frame(at: $0), level: cue.levels[$0]) }
    }
}

private struct SoundExample: View {
    private typealias Cue = FirstRunSoundCue
    let animates: Bool
    let hapticStrength: PlaybackHapticStrength
    @State private var player: AVQueuePlayer?
    @State private var looper: AVPlayerLooper?
    #if os(iOS)
    @State private var videoVisible = false
    #endif

    var body: some View {
        GeometryReader { area in
            let unit = area.size.width / 500
            VStack(spacing: 0) {
                Color.black
                    .overlay {
                        Image(.firstRunActionStill).resizable().scaledToFill()
                        if animates, let player {
                            #if os(iOS)
                            FirstRunMovieLayer(player: player, hapticStrength: videoVisible ? hapticStrength : nil)
                                .onScrollVisibilityChange(threshold: 0.2) { videoVisible = $0 }
                            #else
                            FirstRunMovieLayer(player: player)
                            #endif
                        }
                    }
                    .clipped()
                    .overlay(alignment: .top) {
                        HStack {
                            Label("firstRun.preview.vibration", systemImage: "iphone.radiowaves.left.and.right")
                                .font(.system(size: 16 * unit, weight: .semibold))
                                .padding(.horizontal, 12 * unit)
                                .padding(.vertical, 8 * unit)
                                .background(.black.opacity(0.52), in: .capsule)
                            Spacer()
                            Text(verbatim: "NASA / Artemis I")
                                .font(.system(size: 13 * unit, weight: .medium))
                                .shadow(color: .black, radius: 3)
                        }
                        .padding(16 * unit)
                    }
                TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !animates || player == nil)) { _ in
                    // The poster is frame 200. Keep its highlight until the video clock is ready.
                    let time = animates ? player?.currentTime().seconds : nil
                    let position = time.flatMap { $0.isFinite ? $0 : nil } ?? Cue.liftoff.time
                    timelineContent(progress: min(1, max(0, position / Cue.duration)), unit: unit)
                }
                .padding(.horizontal, 16 * unit)
                .padding(.vertical, 14 * unit)
            }
            .foregroundStyle(.white)
            .background(Color(white: 0.055))
            .clipShape(.rect(cornerRadius: 24 * unit))
        }
        .task(id: animates) {
            stop()
            guard animates, let url = Bundle.main.url(forResource: "FirstRunAction", withExtension: "mp4") else { return }
            let queue = AVQueuePlayer()
            queue.isMuted = true
            queue.preventsDisplaySleepDuringVideoPlayback = false
            queue.allowsExternalPlayback = false
            #if os(iOS)
            guard !SilentAutoplayAudio.requiresStillImage else { return }
            await SilentAutoplayAudio.prepare(queue)
            guard !Task.isCancelled, !SilentAutoplayAudio.requiresStillImage else { return }
            #endif
            looper = AVPlayerLooper(player: queue, templateItem: AVPlayerItem(url: url))
            player = queue
            queue.play()
        }
        .onDisappear { stop() }
    }

    private func stop() {
        player?.pause()
        looper?.disableLooping()
        looper = nil
        player?.removeAllItems()
        player = nil
    }

    private func timelineContent(progress: Double, unit: CGFloat) -> some View {
        VStack(spacing: 10 * unit) {
            Canvas { context, size in
                let head = size.width * progress
                for (frame, level) in Cue.samples {
                    let x = size.width * CGFloat(frame) / CGFloat(Cue.frameCount)
                    let height = max(4 * unit, size.height * CGFloat(level))
                    let bar = CGRect(x: x - 2 * unit, y: (size.height - height) / 2, width: 4 * unit, height: height)
                    let color = x <= head ? Color.cyan : .white.opacity(0.63)
                    context.fill(Path(roundedRect: bar, cornerRadius: 2 * unit), with: .color(color))
                }
                if progress < 1 {
                    let line = CGRect(x: head - unit, y: 0, width: 2 * unit, height: size.height)
                    context.fill(Path(line), with: .color(.white))
                }
            }
            .frame(height: 42 * unit)
            HStack(alignment: .top, spacing: 0) {
                ForEach(Cue.scene.indices, id: \.self) { index in
                    let cue = Cue.scene[index]
                    VStack(spacing: 4 * unit) {
                        Text(verbatim: "00:0\(Int(cue.time))")
                            .font(.system(size: 14 * unit, weight: .medium).monospacedDigit())
                            .foregroundStyle(min(2, Int(progress * 3)) == index ? Color.cyan : .white.opacity(0.75))
                        Text(cue.title).font(.system(size: 18 * unit, weight: .bold))
                        Text(cue.sensation)
                            .font(.system(size: 16 * unit))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .multilineTextAlignment(.center)
                    .lineLimit(1).minimumScaleFactor(0.77)
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }
}

#if os(macOS)
private struct FirstRunMovieLayer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspectFill
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view.layer as? AVPlayerLayer)?.player = player
    }
}
#else
private struct FirstRunMovieLayer: UIViewRepresentable {
    let player: AVPlayer

    #if os(iOS)
    let hapticStrength: PlaybackHapticStrength?

    func makeCoordinator() -> FirstRunSoundHaptics { FirstRunSoundHaptics() }

    static func dismantleUIView(_ view: HomeHeroTrailerVideoView, coordinator: FirstRunSoundHaptics) {
        coordinator.stop()
        view.playerLayer.player = nil
    }
    #endif

    func makeUIView(context: Context) -> HomeHeroTrailerVideoView {
        let view = HomeHeroTrailerVideoView()
        view.cropsCaptionArea = false
        return view
    }

    func updateUIView(_ view: HomeHeroTrailerVideoView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        #if os(iOS)
        context.coordinator.connect(to: view.playerLayer, strength: hapticStrength)
        #endif
    }
}
#endif

private struct ChannelsExample: View {
    let animates: Bool
    @State private var start = Date()
    @Environment(\.locale) private var locale

    private struct Listing {
        let number: String
        let now: String.LocalizationValue
        let next: String.LocalizationValue
        let split: CGFloat
    }

    // Only the programme is fictional. Channel identities and logo assets come from the built-in lineup.
    private static let schedule = [
        Listing(number: "10", now: FirstRunFilm.inception.title, next: "firstRun.preview.hits.next", split: 0.54),
        Listing(number: "11", now: "firstRun.preview.adventure.now", next: "firstRun.preview.adventure.next", split: 0.44),
        Listing(number: "15", now: "firstRun.preview.comedy.now", next: "firstRun.preview.comedy.next", split: 0.51),
        Listing(number: "23", now: FirstRunFilm.soul.title, next: FirstRunFilm.wildRobot.title, split: 0.48)
    ]

    var body: some View {
        GeometryReader { area in
            let column = area.size.width * 0.455
            let remaining = area.size.width - column
            let ruler = area.size.height * 0.11
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    HStack(spacing: 7) {
                        Circle().fill(Color.Theme.recording).frame(width: 9, height: 9)
                        Text("firstRun.preview.onAir").font(.headline)
                    }
                    .frame(width: column)
                    ForEach(["19:00", "20:00", "21:00"], id: \.self) { time in
                        GuideRulerCellContent(label: time, dayLabel: nil)
                    }
                }
                .frame(height: ruler)

                ForEach(Self.schedule, id: \.number) { listing in
                    if let channel = LibraryChannelCatalog.ownerChannels.first(where: { $0.sourceNumber == listing.number }) {
                        HStack(spacing: 0) {
                            GuideChannelCellContent(name: channel.name, number: listing.number, logoURL: nil,
                                                    isFavorite: false, isFocused: false, tint: .primary,
                                                    metrics: metrics, libraryChannel: channel)
                                .frame(width: column)
                            program(listing.now, airing: true)
                                .frame(width: remaining * listing.split)
                            program(listing.next, airing: false)
                        }
                    }
                }
            }
            .background(.regularMaterial, in: .rect(cornerRadius: 18))
            .clipShape(.rect(cornerRadius: 18))
            .overlay(alignment: .topLeading) {
                // The demo clock advances within the current programme, just like the guide.
                TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !animates)) { timeline in
                    let seconds = animates ? max(0, timeline.date.timeIntervalSince(start)) : 0
                    let position = animates ? 0.025 + seconds.truncatingRemainder(dividingBy: 22) / 60 : 0.18
                    let beat = 0.5 + 0.5 * sin(seconds * 3.6)
                    Rectangle().fill(Color.Theme.recording.opacity(0.82))
                        .frame(width: area.size.width / 215, height: area.size.height - ruler)
                        .overlay(alignment: .top) {
                            Circle().fill(Color.Theme.recording)
                                .frame(width: ruler * 0.22, height: ruler * 0.22)
                                .background {
                                    Circle().fill(Color.Theme.recording.opacity(0.32))
                                        .scaleEffect(1.35 + beat)
                                }
                                .offset(y: -ruler * 0.11)
                        }
                        .offset(x: column + remaining * position, y: ruler)
                }
            }
        }
        #if os(tvOS)
        .environment(\.colorScheme, .dark)
        #endif
    }

    private var metrics: GuideMetrics {
        var metrics = GuideMetrics.current
        metrics.channelLogoSize = metrics == .tv ? 84 : 52
        return metrics
    }

    private func program(_ title: String.LocalizationValue, airing: Bool) -> some View {
        GuideProgramCellContent(title: String(localized: title, locale: locale), isAiring: airing,
                                hasTimer: false, isFocused: false, tint: .primary)
    }
}
