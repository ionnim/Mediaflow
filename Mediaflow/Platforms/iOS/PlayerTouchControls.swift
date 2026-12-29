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
    var chromeInsets: EdgeInsets = .init()
    private var centerOffset: CGSize {
        CGSize(width: (chromeInsets.trailing - chromeInsets.leading) / 2,
               height: (chromeInsets.bottom - chromeInsets.top) / 2)
    }
    var episodeImageURL: (JellyfinItem) -> URL? = { _ in nil }
    var chapterThumbnail: (Int) async -> CGImage? = { _ in nil }
    /// The channel strip, when the controls have their own panel below the iPhone Duo fold.
    var centerContent: AnyView? = nil

    @AccessibilityFocusState private var musicTriggerFocused: Bool
    @State private var activePicker: PickerKind?
    @State private var timelineDrag = PlayerTimelineDrag()
    @GestureState private var timelineTouchX: CGFloat?
    private enum Space: Hashable { case controls }
    @State private var audioRowsHeight: CGFloat?
    @State private var revealedItemID: String?
    @State private var synopsisContentHeight: CGFloat?
    @Environment(\.horizontalSizeClass) private var hSizeClass
    private var isPad: Bool { hSizeClass == .regular }

    private enum PickerKind: Hashable {
        case mediaOptions, audio, subtitle, secondarySubtitle, quality, speed
        case audioSpeakers, audioDialogue, audioDialogueLevel, audioNightMode, audioDelay
        case details, episodes, scenes, music

        var isInformation: Bool { self == .details || self == .episodes || self == .scenes || self == .music }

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
            case .music: "recognition.action"
            }
        }
    }

    private var tint: Color { tintColor }
    private var controls: PlayerControlsLayout { viewModel.preferences.playerControls }
    var showsHaptics: Bool {
        PlaybackHaptics.isPhone && !viewModel.isLiveSession && controls.isVisible(.playbackHaptics, in: .transport)
    }
    private var hapticsEnabled: Bool { viewModel.preferences.device.playbackHapticsEnabled }
    private var hapticsReason: LocalizedStringResource? {
        if !PlaybackHaptics.isSupported { return PlaybackHapticStatus.unsupportedHardware.reason }
        return hapticsEnabled ? viewModel.playbackHapticStatus.reason : nil
    }
    @Environment(\.appearanceTheme) private var appearanceTheme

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
        .onChange(of: activePicker) { oldValue, newValue in
            if oldValue == .music && newValue == nil { musicTriggerFocused = true }
            viewModel.isTouchPickerOpen = newValue != nil
            viewModel.audioPanelOpen = newValue?.isAudioPicker == true
            if newValue == nil { viewModel.scheduleControlsHide() }
            else { viewModel.cancelControlsHide() }
        }
        .onChange(of: showsControls) { _, visible in
            if !visible { activePicker = nil }
        }
        .onChange(of: viewModel.item.id) { _, _ in
            activePicker = nil
            timelineDrag.finish(viewModel, commit: false)
        }
        .onDisappear {
            viewModel.isTouchPickerOpen = false
            viewModel.audioPanelOpen = false
        }
    }

    private func insetChrome<Content: View>(_ content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, isPad ? 32 : 16)
            .padding(chromeInsets)
    }

    private var playerChrome: some View {
        ZStack {
            if showsControls && !viewModel.isLoading && activePicker?.isInformation != true && centerContent == nil && !showsScrubFrame {
                PlayerCenterControls(viewModel: viewModel, size: UIDevice.current.userInterfaceIdiom == .pad ? .pad : .phone)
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
                                if !viewModel.isLoading {
                                    PlayerCenterControls(viewModel: viewModel, size: .folded)
                                }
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
        .coordinateSpace(name: Space.controls)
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
            PlaybackShareAction(model: viewModel)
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

    // MARK: - Bottom controls

    private var bottomBlock: some View {
        VStack(spacing: 6) {
            PlayerNoticeBanner(text: viewModel.transientNotice)
                .allowsHitTesting(false)
            title
                .opacity(showsScrubFrame ? 0 : 1)

            // A pre-roll plays under the movie's item, whose duration belongs to the movie.
            if !viewModel.isPlayingPreroll {
                timeline
                    .accessibilityHidden(viewModel.isLoading)
                    .allowsHitTesting(!viewModel.isLoading)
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

        if inlineClocks {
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

    var mediaOptions: [PlayerControl] {
        visibleTransportControls.filter {
            mediaPicker(for: $0) != nil || ($0 == .playbackHaptics && isLandscape && showsHaptics)
        }
    }

    private var movesUpscalingIntoMore: Bool {
        PlayerOrientation.isPhone && !isLandscape && !viewModel.isLiveSession
            && controls.isVisible(.upscaling, in: .transport) && viewModel.upscaleToggleState != nil
    }

    var moreOptions: [PlayerControl] {
        guard !isLandscape else { return [] }
        var options = mediaOptions
        if movesUpscalingIntoMore { options.append(.upscaling) }
        if controls.isVisible(.stats, in: .transport) { options.append(.stats) }
        return options
    }

    private var footer: some View {
        VStack(alignment: .trailing, spacing: 5) {
            if isLandscape && showsHaptics && hapticsEnabled && !viewModel.isPlayingPreroll,
               let hapticsReason {
                Text(hapticsReason)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .accessibilityHidden(true)
            }
            GlassEffectContainer(spacing: 6) {
                if !isLandscape {
                    let options = moreOptions
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            HStack(spacing: 8) { informationButtons }
                            Spacer(minLength: 8)
                            portraitTransportButtons(options: options)
                        }
                        HStack(spacing: 8) {
                            ScrollView(.horizontal) {
                                HStack(spacing: 8) { informationButtons }
                            }
                            .scrollIndicators(.hidden)
                            .clipped()
                            portraitTransportButtons(options: options)
                        }
                    }
                } else {
                    let media = mediaOptions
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
    }

    @ViewBuilder
    private var informationButtons: some View {
        if !viewModel.isPlayingPreroll {
            ForEach(visibleTransportControls, id: \.self) { control in
                switch control {
                case .details: informationButton(.details)
                case .episodes where viewModel.item.type == .episode && !viewModel.seasonEpisodes.isEmpty:
                    informationButton(.episodes)
                case .chapters where viewModel.chapters.count > 1: informationButton(.scenes)
                case .musicRecognition where isLandscape && viewModel.showsMusicRecognitionButton:
                    glassIcon("music.note", label: Text("recognition.action")) { activePicker = .music }
                        .accessibilityIdentifier("player.recognizeMusic")
                        .accessibilityFocused($musicTriggerFocused)
                default: EmptyView()
                }
            }
        }
    }

    private func portraitTransportButtons(options: [PlayerControl]) -> some View {
        HStack(spacing: 8) {
            if viewModel.isLiveSession && !viewModel.isAtLiveEdge { returnToLiveButton }
            if !viewModel.isPlayingPreroll {
                if controls.isVisible(.upscaling, in: .transport) && !options.contains(.upscaling) {
                    footerButton(.upscaling)
                }
                if !options.isEmpty || showsHaptics {
                    glassIcon("ellipsis", label: Text("player.moreOptions")) { activePicker = .mediaOptions }
                        .accessibilityFocused($musicTriggerFocused)
                }
            }
        }
    }

    @ViewBuilder
    private func transportButtons(media: [PlayerControl]) -> some View {
        if viewModel.isLiveSession && !viewModel.isAtLiveEdge {
            returnToLiveButton
        }
        if !viewModel.isPlayingPreroll {
            ForEach(visibleTransportControls, id: \.self) { control in
                if media.contains(control) {
                    if control == media.first { mediaButtons(media) }
                } else {
                    footerButton(control)
                }
            }
        }
    }

    @ViewBuilder
    private func mediaButtons(_ media: [PlayerControl]) -> some View {
        HStack(spacing: 2) {
            ForEach(media, id: \.self) { control in
                if control == .playbackHaptics { hapticsButton }
                else { mediaPickerButton(control) }
            }
        }
        .padding(.horizontal, 2)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private func mediaPickerButton(_ control: PlayerControl) -> some View {
        glassIcon(PlayerControlsSettingsView.symbol(for: control),
                  label: Text(PlayerControlsSettingsView.label(for: control)), grouped: true) {
            activePicker = mediaPicker(for: control)
        }
    }

    private var hapticStrengthPicker: some View {
        Picker(selection: Bindable(viewModel.preferences.device).playbackHapticsStrength) {
            ForEach(PlaybackHapticStrength.allCases, id: \.self) { strength in
                Text(strength.title).tag(strength)
            }
        } label: {
            Text("settings.playback.haptics.strength")
                .fixedSize(horizontal: false, vertical: true)
        }
        .disabled(!PlaybackHaptics.isSupported)
        .accessibilityIdentifier("playbackHaptics.playerStrength")
    }

    private var hapticsButton: some View {
        let value = String(localized: hapticsEnabled ? "common.on" : "common.off")
            + ". " + String(localized: viewModel.preferences.device.playbackHapticsStrength.title)
        let accessibilityValue = hapticsReason.map { value + ". " + String(localized: $0) } ?? value
        return glassIcon(PlaybackHaptics.symbol, label: Text("player.haptics"),
                         active: hapticsEnabled, grouped: true) {
            viewModel.setPlaybackHapticsEnabled(!hapticsEnabled)
            viewModel.showControlsTemporarily()
        }
        .contextMenu { hapticStrengthPicker.pickerStyle(.inline) }
        .disabled(!PlaybackHaptics.isSupported)
        .opacity(PlaybackHaptics.isSupported ? 1 : 0.5)
        .accessibilityValue(Text(accessibilityValue))
        .accessibilityIdentifier("playbackHaptics.landscape")
    }

    private func mediaPicker(for control: PlayerControl) -> PickerKind? {
        switch control {
        case .musicRecognition where !isLandscape && viewModel.showsMusicRecognitionButton: return .music
        case .audio:
            let hasTracks = !viewModel.mobileSourceAudioTracks.isEmpty
                || (!viewModel.preparesMobileTracks && !viewModel.displayAudioTracks.isEmpty)
            return hasTracks ? .audio : nil
        case .subtitles where !viewModel.mobileSubtitleStreams.isEmpty || viewModel.supportsSubtitleSearch: return .subtitle
        case .speed: return .speed
        case .quality where viewModel.supportsQualityChoice: return .quality
        default: return nil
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
            glassIcon(symbol, label: label, active: viewModel.showStatsOverlay, action: toggleStats)
        default:
            EmptyView()
        }
    }

    private func toggleStats() {
        viewModel.showStatsOverlay.toggle()
        viewModel.showControlsTemporarily()
    }

    private func glassIcon(_ symbol: String, label: Text, active: Bool = false,
                           grouped: Bool = false, action: @escaping () -> Void) -> some View {
        let fillSize: CGFloat = grouped ? 36 : 44
        return Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(active ? appearanceTheme.palette.foreground.color : .white)
                .frame(width: 44, height: 44)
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

    private var inlineClocks: Bool { isLandscape && !viewModel.isLiveSession }

    private var showsScrubFrame: Bool {
        viewModel.isScrubbing && viewModel.preferences.showScrubPreview &&
        (viewModel.scrubPreview.previewImage != nil || viewModel.scrubPreview.showsPreviewView)
    }

    /// An overlay never changes the rail's layout as the first image arrives or
    /// a timestamp changes width. Both touch and rail use the same inset space.
    @ViewBuilder
    private func scrubFrame(rail: CGRect, playheadX: CGFloat) -> some View {
        if showsScrubFrame {
            let preview = viewModel.scrubPreview
            let aspect = preview.previewImage.map { CGFloat($0.width) / CGFloat($0.height) } ?? 16.0 / 9
            let frame = PlayerTouchInput.previewFrame(
                rail: rail, fingerX: timelineTouchX ?? rail.minX + playheadX, aspect: aspect,
                pad: UIDevice.current.userInterfaceIdiom == .pad, landscape: isLandscape,
                inlineClocks: inlineClocks)
            if !frame.isEmpty {
                let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                Group {
                    if let image = preview.previewImage {
                        Image(decorative: image, scale: 1).resizable()
                    } else if preview.showsPreviewView, let view = preview.previewView {
                        ScrubPreviewViewHost(view: view)
                    }
                }
                .frame(width: frame.width, height: frame.height)
                .clipShape(shape)
                .overlay(shape.strokeBorder(.white.opacity(0.5), lineWidth: 1))
                .shadow(color: .black.opacity(0.5), radius: 7, y: 3)
                .offset(x: frame.minX - rail.minX, y: frame.minY - rail.minY)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }

    private var scrubber: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let thickness: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 10 : 8
            // upstream #104: on live the rail is a FIXED span of time ending at the live edge, and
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
                    .frame(height: thickness)
                if live {
                    // Before the recording starts: darkened, because a translucent white over the
                    // track composites brighter and would say the opposite of "you do not have this".
                    if availableX > 0 {
                        Capsule().fill(.black.opacity(0.55)).frame(width: availableX, height: thickness)
                    }
                    // Recorded and not yet watched.
                    if edgeX > playheadX {
                        Capsule().fill(.white.opacity(0.4))
                            .frame(width: edgeX - playheadX, height: thickness)
                            .offset(x: playheadX)
                    }
                } else if bufferedX > playheadX {
                    Capsule().fill(.white.opacity(0.4)).frame(width: bufferedX, height: thickness)
                }
                if live {
                    // Quarter-hour marks sit under the played portion of the live rail.
                    ForEach(viewModel.liveRailBlock.quarterHourFractions, id: \.self) { fraction in
                        Capsule().fill(.white.opacity(0.55))
                            .frame(width: 2, height: thickness + 4)
                            .offset(x: width * CGFloat(fraction) - 1)
                    }
                }
                Capsule().fill(.white)
                    .frame(width: max(0, playheadX - fillFrom), height: thickness)
                    .offset(x: fillFrom)
                if live {
                    // The live edge where it actually is inside the block.
                    Capsule().fill(.white).frame(width: 3, height: thickness + 8)
                        .offset(x: max(0, min(edgeX, width - 3)))
                }
            }
            .frame(maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                scrubFrame(rail: geo.frame(in: .named(Space.controls)), playheadX: playheadX)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named(Space.controls))
                    .updating($timelineTouchX) { touch, x, _ in x = touch.location.x }
                    .onChanged { value in
                        timelineDrag.update(viewModel, translation: value.translation, width: width)
                    }
                    .onEnded { value in
                        timelineDrag.update(viewModel, translation: value.translation, width: width)
                        timelineDrag.finish(viewModel, commit: true)
                    }
            )
        }
        .frame(height: 44)
        .onChange(of: timelineTouchX != nil) { _, touching in
            if !touching { timelineDrag.finish(viewModel, commit: false) }
        }
        .onDisappear { timelineDrag.finish(viewModel, commit: false) }
        .accessibilityIdentifier("player.timeline")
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
                .frame(minWidth: 44, minHeight: 44)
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

            if picker == .music {
                ScrollView {
                    MusicPanel(model: viewModel) { activePicker = nil }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 260)
            } else if picker == .episodes {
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
        .disabled(viewModel.isLoading)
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
        let estimatedHeight = CGFloat(panelRows.count + (showsHapticsToggle ? 3 : 0)) * (rowHeight + 3)
        let measuresAudio = picker == .audio
        let contentHeight = measuresAudio ? (audioRowsHeight ?? estimatedHeight) : estimatedHeight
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
                        if showsHapticsToggle {
                            hapticsToggle
                            LabeledContent {
                                hapticStrengthPicker.pickerStyle(.menu).labelsHidden().tint(.primary)
                            } label: {
                                Text("settings.playback.haptics.strength")
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: 44)
                        }
                    }
                    // Studio names can wrap, and the format occupies a separate line.
                    .onGeometryChange(for: CGFloat?.self) { proxy in
                        measuresAudio ? proxy.size.height.rounded(.up) : nil
                    } action: { audioRowsHeight = $0 }
                }
                .id(picker)
                .frame(maxHeight: min(contentHeight, isLandscape ? 240 : 312))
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
                    if showsSelection && row.opensSubmenu == nil {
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
                        if let value = row.value, !value.isEmpty {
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
            return moreOptions.map { control in
                switch control {
                case .upscaling:
                    return PickerRow(label: viewModel.upscaleChipLabel,
                                     isActive: viewModel.upscaleToggleState == .on,
                                     symbol: viewModel.upscaleChipIcon) { viewModel.toggleUpscaling() }
                case .stats:
                    return PickerRow(label: PlayerControlsSettingsView.label(for: control),
                                     isActive: viewModel.showStatsOverlay,
                                     symbol: PlayerControlsSettingsView.symbol(for: control), action: toggleStats)
                default:
                    return PickerRow(label: PlayerControlsSettingsView.label(for: control), isActive: false,
                                     symbol: PlayerControlsSettingsView.symbol(for: control),
                                     opensSubmenu: mediaPicker(for: control)) {}
                }
            }
        case .audio:
            let sourceTracks = viewModel.mobileSourceAudioTracks
            let selection = viewModel.mobileSourceAudioIndex
            let choices = sourceTracks.map { stream in
                let label = TrackDisplayFormatter.pickerLabel(for: stream)
                return PickerRow(label: label.title, isActive: stream.index == selection, value: label.detail) {
                    viewModel.selectMobileSourceAudioTrack(id: stream.index)
                }
            }
            if viewModel.preparesMobileTracks { return choices }
            return choices + viewModel.audioMenuRows.compactMap { row -> PickerRow? in
                switch row {
                case .track(let id):
                    guard sourceTracks.isEmpty, let track = viewModel.displayAudioTracks.first(where: { $0.id == id })
                    else { return nil }
                    let label = TrackDisplayFormatter.audioPickerLabel(for: track, stream: viewModel.mobileAudioStream(engineID: id))
                    return PickerRow(label: label.title, isActive: id == viewModel.activeAudioIndex, value: label.detail) {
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
            if !viewModel.preparesMobileTracks && !viewModel.secondarySubtitleCandidates.isEmpty {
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
                                  isActive: viewModel.mobileSubtitleIndex == nil) {
                viewModel.selectMobileSubtitleTrack(id: nil)
            })
            rows += viewModel.mobileSubtitleStreams.map { stream in
                PickerRow(label: TrackDisplayFormatter.subtitleStreamDisplayName(for: stream),
                          isActive: stream.index == viewModel.mobileSubtitleIndex,
                          deleteStreamIndex: stream.isExternal == true && !viewModel.preparesMobileTracks ? stream.index : nil) {
                    viewModel.selectMobileSubtitleTrack(id: stream.index)
                }
            }
            if !viewModel.preparesMobileTracks && viewModel.supportsSubtitleOffset {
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
                    viewModel.selectMobileSpeed(index: idx)
                }
            }
        case .audioDelay, .details, .episodes, .scenes, .music:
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

    @GestureState private var drag: (start: Float, level: Float)?
    private var displayValue: Float { drag?.level ?? value }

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
                    .frame(height: drag == nil ? 5 : 8)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: PlayerTouchInput.sliderDragThreshold)
                            .updating($drag) { touch, state, _ in
                                let start = state?.start ?? value
                                if let level = PlayerTouchInput.sliderFraction(
                                    from: start, translation: touch.translation, width: width, dragging: state != nil) {
                                    state = (start, level)
                                }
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
        .animation(drag == nil ? .easeOut(duration: 0.2) : nil, value: displayValue)
        .onChange(of: drag != nil) { _, editing in onEditingChanged(editing) }
        .onChange(of: drag?.level) { _, level in
            if let level { setValue(level) }
        }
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
}
