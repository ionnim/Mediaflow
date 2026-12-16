import SwiftUI

struct FirstRunOnboardingView: View {
    let settings: ProfileSettingsRegistry.Settings
    let onFinish: (FirstRunOnboardingDraft?) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @AccessibilityFocusState private var headingFocused: Bool
    @ScaledMetric(relativeTo: .largeTitle) private var headingSize = 48.0
    @State private var step = Step.recommendations
    @State private var draft = FirstRunOnboardingDraft()
    @FocusState private var navigationFocus: NavigationAction?
    #if !os(tvOS)
    @State private var settingsBounds = CGRect.zero
    #endif

    enum Step: Int, CaseIterable {
        case recommendations, reviews, sound, channels
        case appearance, viewing, playback

        var backdrop: YearRecapReport.Slide {
            switch self {
            case .recommendations: .cover
            case .reviews: .format
            case .sound: .marathon
            case .channels: .rhythm
            case .appearance: .genres
            case .viewing: .persona
            case .playback: .time
            }
        }

        // Reaching the end of the story never commits preferences. Only Done can do that.
        func turning(_ delta: Int) -> Step {
            guard delta == 1 || delta == -1 else { return self }
            return Step(rawValue: rawValue + delta) ?? self
        }

        var feature: FirstRunFeature? {
            switch self {
            case .recommendations: .recommendations
            case .channels: .channels
            case .reviews: .reviews
            case .sound: .sound
            case .appearance, .viewing, .playback: nil
            }
        }

        var title: LocalizedStringKey {
            switch self {
            case .recommendations: "firstRun.recommendations.title"
            case .channels: "firstRun.channels.title"
            case .reviews: "firstRun.reviews.title"
            case .sound: "player.haptics"
            case .appearance: "firstRun.appearance.title"
            case .viewing: "firstRun.viewing.title"
            case .playback:
                #if os(iOS)
                PlaybackHaptics.isSupported ? "firstRun.playback.title" : "firstRun.playback.audioVideo.title"
                #else
                "firstRun.playback.audioVideo.title"
                #endif
            }
        }

        var subtitle: LocalizedStringKey {
            switch self {
            case .recommendations:
                #if os(macOS)
                "firstRun.recommendations.mac.subtitle"
                #else
                "firstRun.recommendations.subtitle"
                #endif
            case .channels: "firstRun.channels.subtitle"
            case .reviews: "firstRun.reviews.subtitle"
            case .sound:
                FirstRunFeature.isPhone ? "firstRun.sound.phone.subtitle" : "firstRun.sound.subtitle"
            case .appearance, .viewing: "firstRun.settings.profile"
            case .playback: "firstRun.settings.device"
            }
        }

        var settings: [FirstRunSetting] {
            switch self {
            case .appearance:
                #if os(iOS)
                [.systemTheme, .spoilers, .themeSongs]
                #else
                [.spoilers, .themeSongs]
                #endif
            case .viewing:
                [.rememberTracks, .autoplayNextEpisode, .autoSkipIntro]
            case .playback:
                #if os(iOS)
                PlaybackHaptics.isSupported ? [.haptics, .losslessAudio, .upscaling] : [.losslessAudio, .upscaling]
                #else
                [.losslessAudio, .upscaling]
                #endif
            case .recommendations, .channels, .reviews, .sound:
                []
            }
        }
    }

    private enum NavigationAction: Hashable {
        case slide, setting(FirstRunSetting), skip, done
    }

    private var isTV: Bool {
        #if os(tvOS)
        true
        #else
        false
        #endif
    }

    var body: some View {
        GeometryReader { area in
            let wide = area.size.width >= 880 && !typeSize.isAccessibilitySize
            let inset: CGFloat = isTV ? 76 : (wide ? 46 : 20)
            let maxWidth: CGFloat = isTV ? 1520 : 1210

            VStack(spacing: 0) {
                header
                    .frame(maxWidth: maxWidth)
                    .padding(.horizontal, inset)
                    .padding(.vertical, isTV ? 20 : 10)
                    .focusSectionCompat()

                GeometryReader { viewport in
                    ScrollView {
                        page(wide: wide)
                            .frame(maxWidth: wide ? maxWidth : 550)
                            .padding(.horizontal, inset)
                            .padding(.vertical, isTV ? 14 : 20)
                            .frame(maxWidth: .infinity, minHeight: viewport.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .id(step)
                    .transition(.opacity)
                    #if !os(tvOS)
                    .coordinateSpace(name: "firstRun.viewport")
                    .simultaneousGesture(pageGesture(width: viewport.size.width))
                    #endif
                    .accessibilityScrollAction { edge in
                        if edge == .leading { turn(1) }
                        if edge == .trailing { turn(-1) }
                    }
                }

                if step == .playback {
                    navigationButton("common.done", action: .done) { onFinish(draft) }
                        #if !os(tvOS)
                        .keyboardShortcut(.defaultAction)
                        #endif
                        .padding(.vertical, isTV ? 20 : 10)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background { YearRecapBackdrop(slide: step.backdrop).ignoresSafeArea() }
        .themedRootBackground()
        .defaultFocus($navigationFocus, .slide)
        .onChange(of: step) {
            headingFocused = true
            navigationFocus = step.settings.first.map(NavigationAction.setting) ?? .slide
        }
        #if os(tvOS)
        .onMoveCommand { direction in
            if direction == .left { turn(-1) }
            if direction == .right { turn(1) }
        }
        .onExitCommand { turn(-1) }
        #else
        .onKeyPress(.leftArrow) { turn(-1); return .handled }
        .onKeyPress(.rightArrow) { turn(1); return .handled }
        #endif
    }

    #if !os(tvOS)
    private func pageGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 16)
            .exclusively(before: SpatialTapGesture())
            .onEnded { value in
                // Leave both taps and drags on the switches to the native controls.
                switch value {
                case .first(let drag):
                    guard step.feature != nil || !settingsBounds.contains(drag.startLocation) else { return }
                    if let delta = YearRecapNavigation.swipe(drag.translation) { turn(delta) }
                case .second(let tap):
                    guard step.feature != nil || !settingsBounds.contains(tap.location) else { return }
                    turn(YearRecapNavigation.tap(x: tap.location.x, width: width))
                }
            }
    }
    #endif

    private var header: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Image(.mediaflowHorizontalLogo)
                    .resizable()
                    .renderingMode(.template)
                    .scaledToFit()
                    .frame(maxWidth: isTV ? 214 : 132, maxHeight: isTV ? 52 : 32)
                    .accessibilityLabel(Text(verbatim: AppBrand.displayName))
                Spacer(minLength: 0)
                Text(verbatim: "\((step.rawValue + 1).formatted()) / \(Step.allCases.count.formatted())")
                    .font(.subheadline.monospacedDigit().weight(.bold))
                    .accessibilityHidden(true)
                    .fixedSize()
                navigationButton("firstRun.skip", action: .skip) { onFinish(nil) }
            }
            HStack(spacing: 5) {
                ForEach(Step.allCases, id: \.self) { segment in
                    Capsule()
                        .fill(.primary.opacity(segment == step ? 0.95 : (segment.rawValue < step.rawValue ? 0.45 : 0.15)))
                        .frame(height: isTV ? 5 : 3)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("firstRun.progress \(step.rawValue + 1) \(Step.allCases.count)"))
            .accessibilityIdentifier("firstRun.progress")
            .accessibilityAdjustableAction { direction in turn(direction == .increment ? 1 : -1) }
        }
    }

    @ViewBuilder
    private func page(wide: Bool) -> some View {
        if wide {
            HStack(alignment: .center, spacing: isTV ? 88 : 56) {
                copy(wide: true)
                    .frame(maxWidth: isTV ? 560 : 402, alignment: .leading)
                exampleOrSettings
                    .frame(maxWidth: isTV ? 890 : 680)
            }
        } else {
            VStack(spacing: 24) {
                if step.feature != nil, !typeSize.isAccessibilitySize {
                    exampleOrSettings
                    copy(wide: false)
                } else {
                    copy(wide: false)
                    exampleOrSettings
                }
            }
        }
    }

    private func copy(wide: Bool) -> some View {
        VStack(alignment: wide ? .leading : .center, spacing: isTV ? 24 : 14) {
            Text(step.title)
                .font(.system(size: headingSize * (isTV ? 1.4 : (wide ? 1 : 0.77)), weight: .black, design: .rounded))
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($headingFocused)
                .accessibilityIdentifier("firstRun.title")
            Text(step.subtitle)
                .font(.body)
                .foregroundStyle(.primary.opacity(0.82))
            if step == .recommendations || step == .appearance {
                navigationHint
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(YearRecapPalette(step.backdrop, scheme: colorScheme).paper,
                                in: .rect(cornerRadius: 14))
                    .rotationEffect(.degrees(-2))
                    .padding(.top, 6)
                    .accessibilityHidden(true)
            }
        }
        .multilineTextAlignment(wide ? .leading : .center)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var navigationHint: some View {
        #if os(tvOS)
        Label("firstRun.navigate.tv", systemImage: "chevron.left.chevron.right")
        #elseif os(macOS)
        Label("firstRun.navigate.mac", systemImage: "arrow.left.arrow.right")
        #else
        Label("firstRun.navigate.touch", systemImage: "hand.draw.fill")
        #endif
    }

    @ViewBuilder
    private var exampleOrSettings: some View {
        if let feature = step.feature {
            FirstRunOnboardingPreview(feature: feature, hapticStrength: settings.playback.device.playbackHapticsStrength)
                .contentShape(Rectangle())
                .focusable()
                .focused($navigationFocus, equals: .slide)
                .focusEffectDisabled()
                #if os(tvOS)
                .onTapGesture { turn(1) }
                #endif
        } else {
            #if os(tvOS)
            TVSettingsGroup {
                settingRows
            }
            .focusSectionCompat()
            #else
            VStack(spacing: 0) {
                settingRows
            }
            .background(Color(white: colorScheme == .dark ? 0.06 : 1).opacity(0.86), in: .rect(cornerRadius: 24))
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named("firstRun.viewport"))
            } action: { settingsBounds = $0 }
            .overlay {
                RoundedRectangle(cornerRadius: 24).strokeBorder(.primary.opacity(0.12))
                    .allowsHitTesting(false)
            }
            #endif
        }
    }

    private var settingRows: some View {
        ForEach(step.settings, id: \.self) { setting in
            #if !os(tvOS)
            if setting != step.settings.first {
                Divider().padding(.horizontal, 18)
            }
            #endif
            Toggle(isOn: Binding(
                get: { draft.isEnabled(setting, in: settings) },
                set: { draft.set($0, for: setting, in: settings, colorScheme: colorScheme) }
            )) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(setting.title).font(.body.weight(.semibold))
                    Text(setting.subtitle).font(isTV ? .caption : .subheadline)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            #if os(tvOS)
            .toggleStyle(TVSettingsSwitchStyle())
            #else
            .toggleStyle(.switch)
            .tint(.green)
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            #endif
            .focused($navigationFocus, equals: .setting(setting))
            .accessibilityLabel(Text(setting.title))
            .accessibilityHint(Text(setting.subtitle))
            .accessibilityIdentifier("firstRun.setting.\(setting.rawValue)")
        }
    }

    private func navigationButton(_ title: LocalizedStringKey, action: NavigationAction,
                                  perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(title)
                .font(.headline.weight(.semibold))
                .multilineTextAlignment(.center)
                .padding(.horizontal, isTV ? 22 : 8)
                .frame(minHeight: isTV ? 56 : 44)
                #if os(tvOS)
                .foregroundStyle(navigationFocus == action ? Color.black : Color.primary)
                #else
                .foregroundStyle(.primary)
                #endif
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .tint(.primary)
        .focused($navigationFocus, equals: action)
        .accessibilityIdentifier(action == .done ? "firstRun.button.advance" : "firstRun.button.skip")
    }

    private func turn(_ delta: Int) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            step = step.turning(delta)
        }
    }
}

/// A separate presentation keeps the account page in place and leaves the installation latch alone.
struct FirstRunReplayButton: View {
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    @State private var presentation: FirstRunReplaySession?

    private var administratorSession: FirstRunReplaySession? {
        FirstRunReplaySession(appState: appState, credentialGeneration: dependencies.jellyfinCredentialGeneration)
    }

    var body: some View {
        Group {
            if let session = administratorSession {
                replayButton(for: session)
                    .fullScreenCoverCompat(item: $presentation) { replay in
                        let settings = dependencies.profileSettings.settings(for: replay.profile)
                        FirstRunOnboardingView(settings: settings) { draft in
                            if isCurrent(replay) {
                                draft?.apply(to: settings) { dependencies.themeSongPlayer.evaluate() }
                            }
                            presentation = nil
                        }
                        .onChange(of: administratorSession, initial: true) { _, current in
                            if current != replay { presentation = nil }
                        }
                    }
            }
        }
        .onChange(of: administratorSession) { _, _ in presentation = nil }
    }

    @ViewBuilder
    private func replayButton(for session: FirstRunReplaySession) -> some View {
        let button = Button {
            guard isCurrent(session) else { return }
            presentation = session
        } label: {
            Label("firstRun.replay", systemImage: "play.rectangle")
                .foregroundStyle(.primary)
                #if os(tvOS)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
                .contentShape(Rectangle())
                #endif
        }
        .accessibilityIdentifier("settings.profile.replayFirstRun")

        #if os(iOS)
        button.mobileSettingsRow()
        #elseif os(tvOS)
        button.buttonStyle(SettingsTileButtonStyle())
        #else
        button.buttonStyle(.glass).tint(.primary)
        #endif
    }

    private func isCurrent(_ session: FirstRunReplaySession) -> Bool {
        administratorSession == session && dependencies.isActiveProfile(
            ProfileRef(serverID: session.profile.serverID, userID: session.profile.userID)
        )
    }
}

private extension FirstRunSetting {
    var title: LocalizedStringKey {
        switch self {
        case .systemTheme: "firstRun.setting.systemTheme"
        case .spoilers: "firstRun.setting.spoilers"
        case .themeSongs: "settings.playback.themeSongs"
        case .rememberTracks: "settings.playback.rememberTracks"
        case .autoplayNextEpisode: "settings.playback.autoplayNextEp"
        case .autoSkipIntro: "settings.playback.autoSkipIntro"
        case .haptics: "player.haptics"
        case .losslessAudio: "settings.playback.preferLossless"
        case .upscaling: "settings.playback.enhancedUpscaling"
        }
    }

    var subtitle: LocalizedStringKey {
        switch self {
        case .systemTheme: "firstRun.setting.systemTheme.subtitle"
        case .spoilers: "firstRun.setting.spoilers.subtitle"
        case .themeSongs: "firstRun.setting.themeSongs.subtitle"
        case .rememberTracks: "settings.playback.rememberTracks.subtitle"
        case .autoplayNextEpisode: "settings.playback.autoplayNextEp.subtitle"
        case .autoSkipIntro: "firstRun.setting.autoSkipIntro.subtitle"
        case .haptics: "firstRun.setting.haptics.subtitle"
        case .losslessAudio: "firstRun.setting.lossless.subtitle"
        case .upscaling: "firstRun.setting.upscaling.subtitle"
        }
    }
}
