import SwiftUI
import AetherEngine

/// Fullscreen touch controls for iPhone and iPad. Picture gestures are mounted underneath.
struct PlayerTouchControls: View {
    let viewModel: PlayerViewModel
    let onDismiss: () -> Void
    var onMinimize: (() -> Void)? = nil
    let tintColor: Color
    var isLandscape = false
    var showsControls = true
    var showsNextEpisodeInFooter = true
    var chromeInsets: EdgeInsets = .init()
    var centerOffset: CGSize = .zero
    var episodeImageURL: (JellyfinItem) -> URL? = { _ in nil }
    var chapterThumbnail: (Int) async -> CGImage? = { _ in nil }
    /// The channel strip, when the controls have their own panel below the iPhone Duo fold.
    var centerContent: AnyView? = nil

    @State private var activePicker: PickerKind?
    @State private var revealedItemID: String?
    @State private var synopsisContentHeight: CGFloat?
    @Environment(\.horizontalSizeClass) private var hSizeClass
    private var isPad: Bool { hSizeClass == .regular }

    private enum PickerKind: Hashable {
        case mediaOptions, audio, subtitle, secondarySubtitle, quality, speed
        case audioSpeakers, audioDialogue, audioDialogueLevel, audioNightMode, audioDelay
        case details, episodes, scenes

        var isInformation: Bool { self == .details || self == .episodes || self == .scenes }

        var isAudioPicker: Bool {
            switch self {
            case .audio, .audioSpeakers, .audioDialogue, .audioDialogueLevel, .audioNightMode, .audioDelay: true
            default: false
            }
        }

        var title: LocalizedStringResource {
            switch self {
            case .mediaOptions: "player.moreOptions"
            case .audio: "player.audio"
            case .audioSpeakers: "settings.playback.speakers"
            case .audioDialogue: "settings.playback.dialogueBoost"
            case .audioDialogueLevel: "player.audio.dialogueLevel"
            case .audioNightMode: "settings.playback.nightMode"
            case .audioDelay: "settings.playback.audioDelay"
            case .subtitle, .secondarySubtitle: "player.subtitles"
            case .quality: "settings.playback.quality"
            case .speed: "playerControls.control.speed"
            case .episodes: "player.episodes"
            case .details: "player.details"
            case .scenes: "player.scenes"
            }
        }
    }

    private var tint: Color { tintColor }
    private var controls: PlayerControlsLayout { viewModel.preferences.playerControls }
    private var showsHaptics: Bool { PlaybackHaptics.isPhone && !viewModel.isLiveSession }
    private var hapticsEnabled: Bool { viewModel.preferences.device.playbackHapticsEnabled }
    private var hapticsReason: LocalizedStringResource? {
        if !PlaybackHaptics.isSupported { return PlaybackHapticStatus.unsupportedHardware.reason }
        return hapticsEnabled ? viewModel.playbackHapticStatus.reason : nil
    }
    @Environment(\.appearanceTheme) private var appearanceTheme

    /// Window-safe content width minus the given horizontal margin per side; UIKit truth, immune to
    /// the corrupt SwiftUI safe rect used by AVKit. nil (no window yet) lets
    /// .frame(width:) fall through to flexible layout.
    static func chromeContentWidth(margin: CGFloat) -> CGFloat? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
            ?? UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.windows.first }
                .first
        guard let window else { return nil }
        let insets = window.safeAreaInsets
        return max(0, window.bounds.width - insets.left - insets.right - margin * 2)
    }

    var body: some View {
        ZStack {
            // Only the controls and panels are inset. The backdrop fills the player viewport.
            if showsControls && activePicker?.isInformation == true {
                pickerBackdrop
            }

            insetChrome(playerChrome)
                .allowsHitTesting(!showsControls || activePicker?.isInformation != false)
                .accessibilityHidden(showsControls && activePicker?.isInformation == false)

            if showsControls, let picker = activePicker, !picker.isInformation {
                pickerBackdrop
                insetChrome(pickerPanel(picker))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .tint(tint)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .accessibilityAction(.escape) { activePicker = nil }
        .onChange(of: isLandscape) { _, landscape in
            if landscape && activePicker == .mediaOptions { activePicker = nil }
        }
        .onChange(of: activePicker) { _, newValue in
            viewModel.audioPanelOpen = newValue?.isAudioPicker == true
            if newValue == nil { viewModel.scheduleControlsHide() }
            else { viewModel.cancelControlsHide() }
        }
        .onChange(of: showsControls) { _, visible in
            if !visible { activePicker = nil }
        }
        .onChange(of: viewModel.item.id) { activePicker = nil }
        .onDisappear { viewModel.audioPanelOpen = false }
    }

    private func insetChrome<Content: View>(_ content: Content) -> some View {
        content
            .frame(width: Self.chromeContentWidth(margin: isPad ? 32 : 16))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(chromeInsets)
    }

    private var playerChrome: some View {
        ZStack {
            if showsControls && activePicker?.isInformation != true && centerContent == nil {
                playPauseButton(size: isPad ? 76 : 64)
                    .offset(x: centerOffset.width, y: centerOffset.height)
            }
            VStack(spacing: 0) {
                topBar
                if showsControls {
                    if let picker = activePicker, picker.isInformation {
                        informationPanel(picker)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    } else {
                        if let centerContent {
                            VStack(spacing: 4) {
                                playPauseButton(size: 44)
                                centerContent
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            Spacer(minLength: 0)
                        }
                        bottomBlock
                    }
                } else {
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var pickerBackdrop: some View {
        Color.black.opacity(0.28)
            .onTapGesture { activePicker = nil }
            .accessibilityHidden(true)
    }

    // MARK: - Top bar

    private var topBar: some View {
        VStack(alignment: .trailing, spacing: 5) {
            HStack(alignment: .center, spacing: 0) {
                leadingActions
                Spacer(minLength: 8)
                volumeControl
            }
            HStack(spacing: 8) {
                if let speedIndex = viewModel.visibleSpeedIndex {
                    SpeedBadge(index: speedIndex)
                }
                if showsControls && viewModel.videoFormat != .sdr {
                    VideoFormatBadge(format: viewModel.videoFormat, compact: true)
                }
            }
            .allowsHitTesting(false)
        }
        .padding(.top, isPad ? 16 : 8)
    }

    private var leadingActions: some View {
        HStack(spacing: 8) {
            closeButton
            topActions
        }
        .opacity(showsControls ? 1 : 0)
        .allowsHitTesting(showsControls)
        .accessibilityHidden(!showsControls)
    }

    private var volumeControl: some View {
        let visible = showsControls || viewModel.showsVolumeFeedback
        return PlayerVolumeSlider(value: viewModel.systemVolume, setValue: viewModel.setVolume) { isEditing in
            if isEditing {
                if !showsControls { viewModel.showControlsTemporarily() }
                viewModel.cancelControlsHide()
            } else if activePicker == nil {
                viewModel.scheduleControlsHide()
            }
        }
        .frame(minWidth: 72, maxWidth: isLandscape ? (isPad ? 188 : 160) : 120)
        .layoutPriority(1)
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .accessibilityHidden(!visible)
        .animation(.easeInOut(duration: 0.2), value: visible)
    }

    private var titleLines: PlayerTitleLines {
        PlayerTitleLines(item: viewModel.item, spoilerPolicy: viewModel.spoilerPolicy, includesMetadata: false)
    }

    private var title: some View {
        let lines = titleLines
        return VStack(alignment: .leading, spacing: 2) {
            if let episode = lines.subtitle {
                Text(episode)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.82))
                    .lineLimit(1)
            }
            Text(lines.header)
                .font(.title3.weight(.bold))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .allowsHitTesting(false)
    }

    private var closeButton: some View {
        glassIcon("xmark", label: Text("player.mini.close")) {
            // Let the button's event return before dismissing its hosting controller.
            DispatchQueue.main.async { onDismiss() }
        }
    }

    private var topActions: some View {
        HStack(spacing: 0) {
            ForEach(controls.visibleControls(in: .topBar), id: \.self) { control in
                topBarButton(control)
            }
            if let onMinimize {
                glassIcon("pip.enter", label: Text("player.minimize"), grouped: true) {
                    DispatchQueue.main.async { onMinimize() }
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    @ViewBuilder
    private func topBarButton(_ control: PlayerControl) -> some View {
        switch control {
        case .rotationLock where PlayerOrientation.isPhone:
            let locked = viewModel.preferences.playerRotationLocked
            glassIcon(locked ? "lock.rotation" : "lock.open.rotation",
                      label: Text("playerControls.control.rotationLock"), active: locked, grouped: true) {
                viewModel.preferences.playerRotationLocked = !locked
                if locked { PlayerOrientation.follow() }
                else { PlayerOrientation.lockToCurrent() }
            }
            .accessibilityValue(Text(locked ? "common.on" : "common.off"))
        case .childLock:
            glassIcon("lock.fill", label: Text("player.lock.engage"), grouped: true, action: viewModel.lockInput)
        case .airPlay:
            AirPlayRouteButton(tint: .white)
                .frame(width: 44, height: 44)
                .accessibilityLabel(Text("playerControls.control.airPlay"))
        default:
            EmptyView()
        }
    }

    private func playPauseButton(size: CGFloat) -> some View {
        glassIcon(viewModel.isPlaying ? "pause.fill" : "play.fill",
                  label: Text(viewModel.isPlaying ? "player.mini.pause" : "player.mini.play"),
                  size: size, action: viewModel.togglePlayPause)
    }

    // MARK: - Bottom controls

    private var bottomBlock: some View {
        VStack(spacing: 6) {
            PlayerNoticeBanner(text: viewModel.transientNotice)
                .allowsHitTesting(false)
            if viewModel.isScrubbing, let image = viewModel.scrubPreview.previewImage {
                Image(decorative: image, scale: 1.0)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(height: isLandscape ? (isPad ? 112 : 76) : (isPad ? 150 : 110))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.Theme.hairline, lineWidth: 1))
                    .frame(maxWidth: .infinity, alignment: isLandscape ? .leading : .center)
                    .allowsHitTesting(false)
            }

            title

            // A pre-roll plays under the movie's item, whose duration belongs to the movie.
            if !viewModel.isPlayingPreroll {
                timeline
            }

            footer
        }
        .padding(.bottom, isPad ? 10 : 6)
    }

    @ViewBuilder
    private var timeline: some View {
        if viewModel.isLiveSession {
            LiveRailLabels(viewModel: viewModel)
            LiveNextUpLine(viewModel: viewModel)
        }

        if isLandscape && !viewModel.isLiveSession {
            HStack(spacing: 10) {
                timelineClock(positionLabel)
                scrubber
                timelineClock(viewModel.totalTime)
            }
        } else {
            HStack {
                timelineClock(positionLabel)
                Spacer()
                if viewModel.isLiveSession {
                    LiveBadge(isAtLiveEdge: viewModel.isAtLiveEdge, horizontalPadding: 10, verticalPadding: 5)
                } else {
                    timelineClock(viewModel.totalTime)
                }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)

            scrubber
                .padding(.top, -10)
        }
    }

    private func timelineClock(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.medium).monospacedDigit())
            .fixedSize()
            .accessibilityHidden(true)
            .allowsHitTesting(false)
    }

    private var positionLabel: String {
        if viewModel.isLiveSession { return viewModel.livePositionLabel }
        return viewModel.isScrubbing ? viewModel.scrubTime : viewModel.currentTime
    }

    // MARK: - Footer actions

    private var visibleTransportControls: [PlayerControl] { controls.visibleControls(in: .transport) }

    private var offersEpisodes: Bool {
        viewModel.item.type == .episode && !viewModel.seasonEpisodes.isEmpty
            && controls.isVisible(.episodes, in: .transport)
    }

    private var offersScenes: Bool {
        viewModel.chapters.count > 1 && controls.isVisible(.chapters, in: .transport)
    }

    var mediaOptions: [PlayerControl] {
        visibleTransportControls.filter { mediaPicker(for: $0) != nil }
    }

    private var footer: some View {
        let media = mediaOptions
        return VStack(alignment: .trailing, spacing: 5) {
            if isLandscape && showsHaptics && hapticsEnabled && !viewModel.isPlayingPreroll,
               let hapticsReason {
                Text(hapticsReason)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .accessibilityHidden(true)
            }
            GlassEffectContainer(spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        HStack(spacing: 8) { informationButtons }
                        Spacer(minLength: 8)
                        HStack(spacing: 8) { transportButtons(media: media) }
                    }
                    FlowLayout(alignment: .leading, spacing: 8) {
                        informationButtons
                        transportButtons(media: media)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var informationButtons: some View {
        if !viewModel.isPlayingPreroll {
            informationButton(.details)
            if offersEpisodes { informationButton(.episodes) }
            if offersScenes { informationButton(.scenes) }
        }
    }

    @ViewBuilder
    private func transportButtons(media: [PlayerControl]) -> some View {
        if viewModel.isLiveSession && !viewModel.isAtLiveEdge {
            returnToLiveButton
        }
        if let segment = viewModel.activeSkipSegment {
            glassIcon("forward.end.fill", label: Text(segment.kind.buttonLabel)) {
                viewModel.skipActiveSegment()
                viewModel.showControlsTemporarily()
            }
        }
        if showsNextEpisodeInFooter, viewModel.showNextEpisodeOverlay, let next = viewModel.nextEpisode {
            nextEpisodeButton(next)
        }
        if !viewModel.isPlayingPreroll {
            if media.isEmpty && showsHaptics { mediaButtons(media) }
            ForEach(visibleTransportControls, id: \.self) { control in
                if media.contains(control) {
                    if control == media.first { mediaButtons(media) }
                } else {
                    footerButton(control)
                }
            }
        }
    }

    private func nextEpisodeButton(_ item: JellyfinItem) -> some View {
        let countdown = NextEpisodeCountdown.ringTarget(
            remaining: viewModel.isCountdownActive ? viewModel.nextEpisodeCountdown : 0,
            total: viewModel.nextEpisodeCountdownTotal)
        return Button {
            Task { await viewModel.playNextEpisode() }
        } label: {
            HStack(spacing: 8) {
                CountdownRingIcon(progress: countdown, diameter: 18)
                    .accessibilityHidden(true)
                Text(NextEpisodePill.label(for: item))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Capsule())
        }
        .fixedSize(horizontal: true, vertical: false)
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    @ViewBuilder
    private func mediaButtons(_ media: [PlayerControl]) -> some View {
        if isLandscape {
            let lastTrackPicker = media.last { $0 == .audio || $0 == .subtitles }
            HStack(spacing: 2) {
                if showsHaptics && lastTrackPicker == nil { hapticsButton }
                ForEach(media, id: \.self) { control in
                    mediaPickerButton(control)
                    if showsHaptics && control == lastTrackPicker { hapticsButton }
                }
            }
            .padding(.horizontal, 2)
            .glassEffect(.regular.interactive(), in: .capsule)
        } else {
            glassIcon("ellipsis", label: Text("player.moreOptions")) { activePicker = .mediaOptions }
        }
    }

    private func mediaPickerButton(_ control: PlayerControl) -> some View {
        glassIcon(PlayerControlsSettingsView.symbol(for: control),
                  label: Text(PlayerControlsSettingsView.label(for: control)), grouped: true) {
            activePicker = mediaPicker(for: control)
        }
    }

    private var hapticsButton: some View {
        let value = String(localized: hapticsEnabled ? "common.on" : "common.off")
        let accessibilityValue = hapticsReason.map { value + ". " + String(localized: $0) } ?? value
        return glassIcon(PlaybackHaptics.symbol, label: Text("player.haptics"),
                         active: hapticsEnabled, grouped: true) {
            viewModel.setPlaybackHapticsEnabled(!hapticsEnabled)
            viewModel.showControlsTemporarily()
        }
        .disabled(!PlaybackHaptics.isSupported)
        .opacity(PlaybackHaptics.isSupported ? 1 : 0.5)
        .accessibilityValue(Text(accessibilityValue))
        .accessibilityIdentifier("playbackHaptics.landscape")
    }

    private func mediaPicker(for control: PlayerControl) -> PickerKind? {
        switch control {
        case .audio where !viewModel.displayAudioTracks.isEmpty: .audio
        case .subtitles where !viewModel.displaySubtitleStreams.isEmpty || viewModel.supportsSubtitleSearch: .subtitle
        case .speed: .speed
        case .quality where viewModel.supportsQualityChoice: .quality
        default: nil
        }
    }

    @ViewBuilder
    private func footerButton(_ control: PlayerControl) -> some View {
        let label = Text(PlayerControlsSettingsView.label(for: control))
        let symbol = PlayerControlsSettingsView.symbol(for: control)
        switch control {
        case .upscaling where viewModel.upscaleToggleState != nil:
            glassIcon(viewModel.upscaleChipIcon, label: Text(viewModel.upscaleChipLabel),
                      active: viewModel.upscaleToggleState == .on) {
                viewModel.toggleUpscaling()
                viewModel.showControlsTemporarily()
            }
        case .stats:
            glassIcon(symbol, label: label, active: viewModel.showStatsOverlay) {
                viewModel.showStatsOverlay.toggle()
                viewModel.showControlsTemporarily()
            }
        default:
            EmptyView()
        }
    }

    private func glassIcon(_ symbol: String, label: Text, active: Bool = false,
                           size: CGFloat = 44, grouped: Bool = false, action: @escaping () -> Void) -> some View {
        let fillSize = grouped ? min(size, 36) : size
        return Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size > 44 ? 28 : 17, weight: .semibold))
                .foregroundStyle(active ? appearanceTheme.palette.foreground.color : .white)
                .frame(width: size, height: size)
                .background {
                    if active {
                        Circle().fill(appearanceTheme.palette.control.color).frame(width: fillSize, height: fillSize)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassEffect(grouped || active ? .identity : .regular.interactive(), in: .circle)
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var returnToLiveButton: some View {
        Button {
            viewModel.returnToLiveEdge()
            viewModel.showControlsTemporarily()
        } label: {
            Label("livetv.returnToLive", systemImage: "forward.end.alt.fill")
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .foregroundStyle(appearanceTheme.palette.foreground.color)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(appearanceTheme.palette.control.color, in: .capsule)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Scrubber

    private var scrubber: some View {
        GeometryReader { geo in
            let width = geo.size.width
            // Sodalite#104: on live the rail is a FIXED span of time ending at the live edge, and
            // what this session actually holds is drawn on it rather than used as its scale. Both
            // numbers come from the view model, so this bar and the tvOS one cannot drift apart.
            let live = viewModel.isLiveSession
            let frac = CGFloat(live ? viewModel.liveDisplayedProgress : viewModel.displayedProgress)
            let playheadX = max(0, min(width, width * frac))
            let bufferedX = max(0, min(width, width * CGFloat(viewModel.bufferedProgress)))
            let rail = viewModel.liveRail
            let availableX = max(0, min(width, width * CGFloat(rail.availableFrom)))
            let edgeX = max(0, min(width, width * CGFloat(rail.liveEdge)))
            let fillFrom = live ? availableX : 0
            ZStack(alignment: .leading) {
                Capsule().fill(live ? Color.Theme.trackOnScrim : .white.opacity(0.25))
                    .frame(height: 6)
                if live {
                    // Before the recording starts: darkened, because a translucent white over the
                    // track composites brighter and would say the opposite of "you do not have this".
                    if availableX > 0 {
                        Capsule().fill(.black.opacity(0.55)).frame(width: availableX, height: 6)
                    }
                    // Recorded and not yet watched.
                    if edgeX > playheadX {
                        Capsule().fill(.white.opacity(0.4))
                            .frame(width: edgeX - playheadX, height: 6)
                            .offset(x: playheadX)
                    }
                } else if bufferedX > playheadX {
                    Capsule().fill(.white.opacity(0.4)).frame(width: bufferedX, height: 6)
                }
                if live {
                    // Quarter-hour marks sit under the played portion of the live rail.
                    ForEach(viewModel.liveRailBlock.quarterHourFractions, id: \.self) { fraction in
                        Capsule().fill(.white.opacity(0.55))
                            .frame(width: 2, height: 10)
                            .offset(x: width * CGFloat(fraction) - 1)
                    }
                }
                Capsule().fill(.white)
                    .frame(width: max(0, playheadX - fillFrom), height: 6)
                    .offset(x: fillFrom)
                if live {
                    // The live edge where it actually is inside the block.
                    Capsule().fill(.white).frame(width: 3, height: 14)
                        .offset(x: max(0, min(edgeX, width - 3)))
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        viewModel.scrub(toFraction: Float(max(0, min(1, value.location.x / max(width, 1)))))
                    }
                    .onEnded { _ in viewModel.commitScrub() }
            )
        }
        .frame(height: 44)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("player.timeline"))
        .accessibilityValue(Text(verbatim: viewModel.isLiveSession
                                 ? positionLabel : "\(positionLabel) / \(viewModel.totalTime)"))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: viewModel.skipByConfiguredInterval(direction: 1)
            case .decrement: viewModel.skipByConfiguredInterval(direction: -1)
            @unknown default: break
            }
        }
    }

    // MARK: - Information

    private func informationButton(_ picker: PickerKind) -> some View {
        let selected = activePicker == picker
        return Button {
            activePicker = picker
        } label: {
            Text(picker.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? .black : .white)
                .lineLimit(1)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background {
                    if selected { Capsule().fill(.white) }
                }
                .contentShape(Capsule())
        }
        .fixedSize(horizontal: true, vertical: false)
        .buttonStyle(.plain)
        .glassEffect(selected ? .identity : .regular.interactive(), in: .capsule)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func informationPanel(_ picker: PickerKind) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 8) {
                FlowLayout(alignment: .leading, spacing: 8) {
                    informationButtons
                }
                glassIcon("xmark", label: Text("common.done")) { activePicker = nil }
            }

            if picker == .episodes {
                episodes
            } else if revealsInformation(for: picker) {
                if picker == .scenes {
                    scenes
                } else {
                    synopsis
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("spoiler.hidden").foregroundStyle(.white.opacity(0.8))
                    Button("spoiler.reveal") { revealedItemID = viewModel.item.id }
                        .buttonStyle(.glass)
                        .tint(.white)
                        .frame(minHeight: 44)
                }
                .padding(.horizontal, 4)
            }
        }
        .padding(12)
        .frame(maxWidth: isLandscape ? 586 : 470)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .padding(.bottom, isPad ? 12 : 8)
    }

    private func revealsInformation(for picker: PickerKind) -> Bool {
        if revealedItemID == viewModel.item.id { return true }
        let surface: SpoilerPolicy.Surface = picker == .scenes ? .artwork : .text
        return !viewModel.spoilerPolicy.isHidden(viewModel.item, surface: surface)
    }

    private var synopsis: some View {
        let limit: CGFloat = isLandscape ? 166 : 280
        return ScrollView {
            synopsisContent.onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                synopsisContentHeight = height
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.top)
        .frame(height: min(synopsisContentHeight ?? limit, limit))
    }

    private var synopsisContent: some View {
        let item = viewModel.item
        let description = item.overview?.trimmingCharacters(in: .whitespacesAndNewlines)
        return HStack(alignment: .top, spacing: 14) {
            if isLandscape, let url = episodeImageURL(item) {
                AsyncCachedImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: { Color.white.opacity(0.08) }
                .frame(width: 132, height: 82)
                .clipShape(.rect(cornerRadius: 10))
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 6) {
                title
                if let description, !description.isEmpty {
                    Text(description).font(.body)
                } else {
                    Text("detail.noDescription").foregroundStyle(.white.opacity(0.75))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 4)
    }

    private var scenes: some View {
        let active = viewModel.activeChapterIndex
        return informationRail {
            ForEach(viewModel.chapters.indices, id: \.self) { index in
                sceneButton(at: index, selected: index == active)
            }
        }
        .id(viewModel.item.id)
    }

    private var episodes: some View {
        ScrollViewReader { proxy in
            informationRail {
                ForEach(viewModel.seasonEpisodes) { episode in
                    episodeButton(episode)
                }
            }
            .onAppear { proxy.scrollTo(viewModel.item.id, anchor: .center) }
        }
    }

    private func informationRail<Cards: View>(@ViewBuilder cards: () -> Cards) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 10, content: cards)
                .padding(2)
        }
        .scrollIndicators(.hidden)
        .frame(height: 129)
        .defaultScrollAnchor(.leading)
    }

    private func sceneButton(at index: Int, selected: Bool) -> some View {
        let chapter = viewModel.chapters[index]
        let name = chapter.name.flatMap { $0.isEmpty ? nil : $0 }
            ?? String(localized: "player.scene.fallback", defaultValue: "Scene \(index + 1)")
        let time = viewModel.formatSeconds(chapter.startSeconds)
        return informationCard(name: name, detail: time, selected: selected) {
            viewModel.selectChapter(at: index)
            activePicker = nil
        } thumbnail: {
            ChapterThumb(index: index, load: chapterThumbnail)
        }
    }

    private func episodeButton(_ episode: JellyfinItem) -> some View {
        let spoilerPolicy = viewModel.spoilerPolicy
        let name = spoilerPolicy.displayName(of: episode)
        let number = EpisodeMetadataFormatter.seasonEpisode(
            season: episode.parentIndexNumber, episode: episode.indexNumber)
        return informationCard(name: name, detail: number, selected: episode.id == viewModel.item.id) {
            activePicker = nil
            Task {
                guard let index = viewModel.seasonEpisodes.firstIndex(where: { $0.id == episode.id }) else { return }
                await viewModel.selectEpisode(at: index)
            }
        } thumbnail: {
            if !spoilerPolicy.isHidden(episode, surface: .artwork), let url = episodeImageURL(episode) {
                AsyncCachedImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.white.opacity(0.1)
                }
            } else {
                Color.white.opacity(0.1)
            }
        }
    }

    private func informationCard<Thumbnail: View>(name: String, detail: String, selected: Bool,
                                                   action: @escaping () -> Void,
                                                   @ViewBuilder thumbnail: () -> Thumbnail) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                thumbnail()
                    .frame(width: 125, height: 70)
                    .clipShape(.rect(cornerRadius: 8))
                    .accessibilityHidden(true)
                Text(name).font(.footnote.weight(.semibold)).lineLimit(1)
                Label {
                    Text(detail).monospacedDigit()
                } icon: {
                    if selected { Image(systemName: "checkmark") }
                }
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.82))
            }
            .padding(5)
            .frame(width: 135, alignment: .leading)
            .background(.white.opacity(selected ? 0.16 : 0.06), in: .rect(cornerRadius: 12))
            .overlay {
                if selected { RoundedRectangle(cornerRadius: 12).strokeBorder(tint, lineWidth: 2) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(name))
        .accessibilityValue(Text(detail))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - Playback options

    private func pickerPanel(_ picker: PickerKind) -> some View {
        let panelRows = rows(for: picker)
        let showsHapticsToggle = picker == .mediaOptions && showsHaptics
        let rowHeight: CGFloat = 44
        let parent = parentPicker(for: picker)
        let returnTo = picker.isAudioPicker && picker != .audio ? parent : nil
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                if let parent {
                    glassIcon("chevron.backward", label: Text("common.back"), grouped: true) { activePicker = parent }
                }
                Text(picker.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .accessibilityAddTraits(.isHeader)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                glassIcon("xmark", label: Text("common.done"), grouped: true) { activePicker = nil }
            }
            .padding(.leading, 8)

            if picker == .audioDelay {
                audioDelayPicker(rowHeight: rowHeight)
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(Array(panelRows.enumerated()), id: \.offset) { _, row in
                            if let step = row.stepper {
                                stepperRow(row, step: step, height: rowHeight)
                            } else {
                                pickerRow(row, height: rowHeight, showsSelection: picker != .mediaOptions,
                                          returnTo: returnTo)
                            }
                        }
                        if showsHapticsToggle { hapticsToggle }
                    }
                }
                .id(picker)
                .frame(maxHeight: min(CGFloat(panelRows.count + (showsHapticsToggle ? 2 : 0))
                    * (rowHeight + 3), isLandscape ? 240 : 312))
            }
        }
        .padding(6)
        .frame(maxWidth: 312)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isLandscape ? .bottomTrailing : .bottom)
        .padding(.bottom, 56)
        .transition(.opacity)
    }

    private var hapticsToggle: some View {
        Toggle(isOn: Binding(get: { hapticsEnabled }, set: viewModel.setPlaybackHapticsEnabled)) {
            HStack(spacing: 10) {
                Image(systemName: PlaybackHaptics.symbol)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("player.haptics")
                    if let hapticsReason {
                        Text(hapticsReason)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .mobileSettingsSwitch()
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .disabled(!PlaybackHaptics.isSupported)
        .accessibilityIdentifier("playbackHaptics.portrait")
    }

    private func parentPicker(for picker: PickerKind) -> PickerKind? {
        switch picker {
        case .secondarySubtitle: .subtitle
        case .audio, .subtitle, .speed, .quality: isLandscape ? nil : .mediaOptions
        case .audioSpeakers, .audioDialogue, .audioNightMode, .audioDelay: .audio
        case .audioDialogueLevel: .audioDialogue
        default: nil
        }
    }

    private func pickerRow(_ row: PickerRow, height: CGFloat, showsSelection: Bool, returnTo: PickerKind?) -> some View {
        HStack(spacing: 0) {
            Button {
                if let submenu = row.opensSubmenu {
                    activePicker = submenu
                } else {
                    row.action()
                    activePicker = returnTo
                }
            } label: {
                HStack(spacing: 10) {
                    if showsSelection && row.value == nil {
                        Image(systemName: "checkmark")
                            .font(.footnote.weight(.semibold))
                            .opacity(row.isActive ? 1 : 0)
                            .frame(width: 16)
                            .accessibilityHidden(true)
                    }
                    if let symbol = row.symbol {
                        Image(systemName: symbol)
                            .frame(width: 24)
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.label)
                            .lineLimit(row.value == nil ? 2 : nil)
                        if let value = row.value {
                            Text(value)
                                .font(.footnote)
                                .foregroundStyle(.white.opacity(0.68))
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                    Spacer(minLength: 0)
                    if row.opensSubmenu != nil {
                        Image(systemName: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.72))
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, row.value == nil ? 0 : 2)
                .frame(minHeight: height)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(row.label))
            .accessibilityValue(Text(row.value ?? ""))
            .accessibilityAddTraits(row.isActive ? .isSelected : [])

            if let deleteIndex = row.deleteStreamIndex {
                Button {
                    activePicker = nil
                    viewModel.requestSubtitleDeletion(streamIndex: deleteIndex)
                } label: {
                    Image(systemName: "trash")
                        .foregroundStyle(Color.Theme.destructive)
                        .frame(width: 44, height: height)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("player.subtitle.delete.confirm"))
                .accessibilityValue(Text(row.label))
            }
        }
        .background(.white.opacity(row.isActive ? 0.16 : 0), in: .rect(cornerRadius: 12))
    }

    private func stepperRow(_ row: PickerRow, step: @escaping (Int) -> Void, height: CGFloat) -> some View {
        HStack(spacing: 0) {
            stepButton("minus", steps: -1, step: step, height: height)
            Button(action: row.action) {
                Text(row.label)
                    .foregroundStyle(.white)
                    .monospacedDigit()
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: height)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            stepButton("plus", steps: 1, step: step, height: height)
        }
    }

    private func stepButton(_ symbol: String, steps: Int, step: @escaping (Int) -> Void,
                            height: CGFloat) -> some View {
        Button { step(steps) } label: {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .frame(width: 52, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(steps < 0 ? "player.adjust.decrease" : "player.adjust.increase"))
    }

    private struct PickerRow {
        let label: String
        let isActive: Bool
        var value: String? = nil
        var symbol: String? = nil
        var opensSubmenu: PickerKind? = nil
        /// Non-nil on a deletable (external/downloaded) subtitle row: shows a trailing trash button.
        var deleteStreamIndex: Int? = nil
        /// Subtitle timing keeps its step buttons. The label runs `action` without closing the panel.
        var stepper: ((Int) -> Void)? = nil
        let action: () -> Void
    }

    private func audioSettingRow(_ picker: PickerKind, value: String) -> PickerRow {
        PickerRow(label: String(localized: picker.title), isActive: false, value: value, opensSubmenu: picker) {}
    }

    private func audioChoices<Value: Equatable>(_ choices: [Value],
                                                selection: ReferenceWritableKeyPath<PlaybackPreferences, Value>,
                                                label: (Value) -> String) -> [PickerRow] {
        let preferences = viewModel.preferences
        return choices.map { choice in
            PickerRow(label: label(choice), isActive: choice == preferences[keyPath: selection]) {
                preferences[keyPath: selection] = choice
            }
        }
    }

    private func audioDelayPicker(rowHeight: CGFloat) -> some View {
        let preferences = viewModel.preferences
        let milliseconds = preferences.audioDelayMilliseconds
        let delay = Binding(get: { Double(preferences.audioDelayMilliseconds) },
                            set: { preferences.audioDelayMilliseconds = Int($0.rounded()) })
        return VStack(spacing: 3) {
            Text(AudioDelay.label(milliseconds))
                .font(.subheadline.monospacedDigit())
                .accessibilityHidden(true)
            Slider(value: delay, in: Double(-AudioDelay.limit)...Double(AudioDelay.limit), step: Double(AudioDelay.step)) {
                Text("settings.playback.audioDelay")
            }
            .frame(minHeight: rowHeight)
            .padding(.horizontal, 10)
            .accessibilityValue(Text(AudioDelay.label(milliseconds)))
            pickerRow(PickerRow(label: String(localized: "common.off"), isActive: milliseconds == 0) {
                preferences.audioDelayMilliseconds = 0
            }, height: rowHeight, showsSelection: true, returnTo: .audio)
        }
    }

    private func rows(for picker: PickerKind) -> [PickerRow] {
        let preferences = viewModel.preferences
        switch picker {
        case .mediaOptions:
            return mediaOptions.map { control in
                PickerRow(label: PlayerControlsSettingsView.label(for: control), isActive: false,
                          symbol: PlayerControlsSettingsView.symbol(for: control),
                          opensSubmenu: mediaPicker(for: control)) {}
            }
        case .audio:
            return viewModel.audioMenuRows.map { row in
                switch row {
                case .track(let id):
                    return PickerRow(label: viewModel.audioMenuLabel(for: row),
                                     isActive: id == viewModel.activeAudioIndex) {
                        viewModel.selectAudioTrack(id: id, userInitiated: true)
                    }
                case .speakers:
                    let value = String(localized: String.LocalizationValue(preferences.speakerLayout.titleKey))
                    return audioSettingRow(.audioSpeakers, value: value)
                case .dialogue:
                    let value = String(localized: preferences.dialogueBoost == .off ? "common.off" : "common.on")
                    return audioSettingRow(.audioDialogue, value: value)
                case .nightMode:
                    return audioSettingRow(.audioNightMode, value: viewModel.nightModeDisplayValue)
                case .delay:
                    let milliseconds = preferences.audioDelayMilliseconds
                    let value = milliseconds == 0 ? String(localized: "common.off") : AudioDelay.label(milliseconds)
                    return audioSettingRow(.audioDelay, value: value)
                }
            }
        case .audioSpeakers:
            return audioChoices(SpeakerLayout.allCases, selection: \.speakerLayout) {
                String(localized: String.LocalizationValue($0.titleKey))
            }
        case .audioDialogue:
            let level = preferences.dialogueBoost
            var choices = [
                PickerRow(label: String(localized: "common.off"), isActive: level == .off) {
                    preferences.dialogueBoost = .off
                },
                PickerRow(label: String(localized: "common.on"), isActive: level != .off) {
                    if preferences.dialogueBoost == .off { preferences.dialogueBoost = .low }
                }
            ]
            if level != .off {
                let value = String(localized: String.LocalizationValue(level.titleKey))
                choices.append(audioSettingRow(.audioDialogueLevel, value: value))
            }
            return choices
        case .audioDialogueLevel:
            return audioChoices(DialogueBoost.allCases.filter { $0 != .off }, selection: \.dialogueBoost) {
                String(localized: String.LocalizationValue($0.titleKey))
            }
        case .audioNightMode:
            return audioChoices(NightMode.allCases, selection: \.nightMode) {
                String(localized: String.LocalizationValue($0.titleKey))
            }
        case .subtitle:
            var rows: [PickerRow] = []
            // Secondary entry at the top, matching the tvOS dropdown header.
            if !viewModel.secondarySubtitleCandidates.isEmpty {
                let secondaryLabel: String
                if let sidx = viewModel.activeSecondarySubtitleIndex,
                   let stream = viewModel.secondarySubtitleCandidates.first(where: { $0.index == sidx }) {
                    secondaryLabel = String(format: String(localized: "player.subtitle.secondary.value", defaultValue: "Secondary: %@"),
                                            TrackDisplayFormatter.subtitleStreamDisplayName(for: stream))
                } else {
                    secondaryLabel = String(localized: "player.subtitle.secondary.none", defaultValue: "Secondary: Off")
                }
                rows.append(PickerRow(label: secondaryLabel,
                                      isActive: viewModel.activeSecondarySubtitleIndex != nil,
                                      opensSubmenu: .secondarySubtitle) {})
            }
            rows.append(PickerRow(label: String(localized: "player.subtitles.off", defaultValue: "Off"),
                                  isActive: viewModel.activeSubtitleIndex == nil) {
                viewModel.selectSubtitleTrack(id: nil, userInitiated: true)
            })
            rows += viewModel.displaySubtitleStreams.map { stream in
                PickerRow(label: TrackDisplayFormatter.subtitleStreamDisplayName(for: stream),
                          isActive: stream.index == viewModel.activeSubtitleIndex,
                          deleteStreamIndex: stream.isExternal == true ? stream.index : nil) {
                    viewModel.selectSubtitleTrack(id: stream.index, userInitiated: true)
                }
            }
            if viewModel.supportsSubtitleOffset {
                rows.append(PickerRow(
                    label: String(format: String(localized: "player.subtitle.offset.value", defaultValue: "Timing: %@"),
                                  PlaybackSettingsView.formatSubtitleDelay(viewModel.itemSubtitleOffset)),
                    isActive: false,
                    stepper: { viewModel.stepSubtitleOffset(by: $0) }) {
                    viewModel.setSubtitleOffset(0)
                })
            }
            if viewModel.supportsSubtitleSearch {
                rows.append(PickerRow(label: String(localized: "player.subtitle.searchOnline", defaultValue: "Search online..."), isActive: false) {
                    viewModel.presentSubtitleSearch()
                })
            }
            return rows
        case .secondarySubtitle:
            var rows: [PickerRow] = [
                PickerRow(label: String(localized: "player.subtitles.off", defaultValue: "Off"),
                          isActive: viewModel.activeSecondarySubtitleIndex == nil) {
                    viewModel.selectSecondarySubtitleTrack(id: nil)
                }
            ]
            rows += viewModel.secondarySubtitleCandidates.map { stream in
                PickerRow(label: TrackDisplayFormatter.subtitleStreamDisplayName(for: stream),
                          isActive: stream.index == viewModel.activeSecondarySubtitleIndex) {
                    viewModel.selectSecondarySubtitleTrack(id: stream.index)
                }
            }
            return rows
        case .quality:
            return viewModel.pickerQualities.map { quality in
                let title = String(localized: String.LocalizationValue(quality.titleKey))
                let hint = viewModel.qualityPickerHint(quality, showsPlaybackStatus: false)
                let label = quality == .original
                    ? hint ?? String(localized: "player.quality.noLimit", defaultValue: "No limit")
                    : hint.map { "\(title) · \($0)" } ?? title
                return PickerRow(label: label, isActive: quality == viewModel.displayedStreamingQuality) {
                    viewModel.selectStreamingQuality(quality)
                }
            }
        case .speed:
            return PlayerViewModel.speedOptions.indices.map { idx in
                PickerRow(label: TransportBar.speedLabel(for: idx),
                          isActive: idx == viewModel.activeSpeedIndex) {
                    viewModel.selectSpeed(index: idx)
                }
            }
        case .audioDelay, .details, .episodes, .scenes:
            return []
        }
    }
}

/// Lazily loads a chapter thumbnail (async CGImage from the session FrameExtractor) for a picker row.
private struct ChapterThumb: View {
    let index: Int
    let load: (Int) async -> CGImage?
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1.0).resizable().aspectRatio(contentMode: .fill)
            } else {
                Color.white.opacity(0.1)
            }
        }
        .task(id: index) { image = await load(index) }
    }
}

/// Uses the session's output volume for both gestures and hardware feedback.
private struct PlayerVolumeSlider: View {
    let value: Float
    let setValue: (Float) -> Void
    let onEditingChanged: (Bool) -> Void

    @GestureState private var dragValue: Float?
    private var displayValue: Float { dragValue ?? value }

    private var speaker: String {
        switch displayValue {
        case ..<0.001: "speaker.slash.fill"
        case ..<0.33: "speaker.wave.1.fill"
        case ..<0.66: "speaker.wave.2.fill"
        default: "speaker.wave.3.fill"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            GeometryReader { geometry in
                let width = geometry.size.width
                Capsule()
                    .fill(.white.opacity(0.28))
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(.white.opacity(0.94))
                            .frame(width: width * CGFloat(displayValue))
                    }
                    .clipShape(Capsule())
                    .frame(height: dragValue == nil ? 5 : 8)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .updating($dragValue) { touch, level, _ in
                                level = volume(at: touch.location.x, width: width)
                            }
                            .onChanged { touch in
                                setValue(volume(at: touch.location.x, width: width))
                            }
                    )
            }
            Image(systemName: speaker)
                .font(.subheadline.weight(.semibold))
                .frame(width: 22)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .glassEffect(.regular.interactive(), in: .capsule)
        .animation(dragValue == nil ? .easeOut(duration: 0.2) : nil, value: displayValue)
        .onChange(of: dragValue != nil) { _, editing in onEditingChanged(editing) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("player.volume"))
        .accessibilityValue(Text(value.formatted(.percent.precision(.fractionLength(0)))))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: setValue(value + 0.0625)
            case .decrement: setValue(value - 0.0625)
            @unknown default: break
            }
        }
    }

    private func volume(at x: CGFloat, width: CGFloat) -> Float {
        Float(min(max(x / max(width, 1), 0), 1))
    }
}
