import SwiftUI

struct FirstRunOnboardingView: View {
    let settings: ProfileSettingsRegistry.Settings
    let onFinish: (FirstRunOnboardingDraft?) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @AccessibilityFocusState private var headingFocused: Bool
    @ScaledMetric(relativeTo: .largeTitle) private var headingSize = 52.0
    @State private var step = Step.recommendations
    @State private var draft = FirstRunOnboardingDraft()
    #if os(tvOS)
    @FocusState private var navigationFocus: NavigationAction?
    #endif

    private enum Step: Int, CaseIterable {
        case recommendations, channels, reviews, sound
        case appearance, viewing, playback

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
            case .sound:
                FirstRunFeature.isPhone ? "firstRun.sound.phone.title" : "firstRun.sound.title"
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
                [.systemTheme, .spoilerProtection, .themeSongs]
                #else
                [.spoilerProtection, .themeSongs]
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

    private enum NavigationAction: String {
        case back, advance, skip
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
            let wide = area.size.width >= 720 && !typeSize.isAccessibilitySize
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
                            .padding(.vertical, isTV ? 32 : 20)
                            .frame(maxWidth: .infinity, minHeight: viewport.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .id(step)
                    .transition(.opacity)
                }

                footer(wide: wide)
                    .frame(maxWidth: maxWidth)
                    .padding(.horizontal, inset)
                    .padding(.vertical, isTV ? 20 : 10)
                    .focusSectionCompat()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .themedRootBackground()
        .onChange(of: step) { headingFocused = true }
        #if os(tvOS)
        .defaultFocus($navigationFocus, .advance)
        .onExitCommand { goBack() }
        #endif
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(.mediaflowHorizontalLogo)
                .resizable()
                .renderingMode(.template)
                .scaledToFit()
                .frame(maxWidth: isTV ? 214 : 132, maxHeight: isTV ? 52 : 32)
                .accessibilityLabel(Text(verbatim: AppBrand.displayName))
            Spacer(minLength: 0)
            navigationButton("firstRun.skip", action: .skip) { onFinish(nil) }
        }
    }

    @ViewBuilder
    private func page(wide: Bool) -> some View {
        if wide {
            HStack(alignment: .center, spacing: isTV ? 88 : 56) {
                copy(wide: true)
                    .frame(maxWidth: isTV ? 490 : 360, alignment: .leading)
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
                .font(.system(size: headingSize * (isTV ? 1.4 : (wide ? 1 : 0.77)), weight: .bold))
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($headingFocused)
                .accessibilityIdentifier("firstRun.title")
            Text(step.subtitle)
                .font(isTV ? .title3 : .body)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(wide ? .leading : .center)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var exampleOrSettings: some View {
        if let feature = step.feature {
            FirstRunOnboardingPreview(feature: feature)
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
            .background(Color.Theme.restFill, in: .rect(cornerRadius: 24))
            .overlay {
                RoundedRectangle(cornerRadius: 24).strokeBorder(Color.Theme.panelEdge)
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
            .accessibilityLabel(Text(setting.title))
            .accessibilityHint(Text(setting.subtitle))
            .accessibilityIdentifier("firstRun.setting.\(setting.rawValue)")
        }
    }

    @ViewBuilder
    private func footer(wide: Bool) -> some View {
        if wide {
            HStack(spacing: 20) {
                progress
                Spacer(minLength: 0)
                navigationButtons
            }
        } else {
            VStack(spacing: 12) {
                progress
                navigationButtons
            }
        }
    }

    private var progress: some View {
        HStack(spacing: 12) {
            HStack(spacing: isTV ? 7 : 5) {
                ForEach(Step.allCases, id: \.rawValue) { segment in
                    Capsule()
                        .fill(Color.primary.opacity(segment == step ? 1 : (segment.rawValue < step.rawValue ? 0.48 : 0.16)))
                        .frame(width: segment == step ? (isTV ? 30 : 20) : (isTV ? 12 : 8), height: isTV ? 6 : 4)
                }
            }
            Text(verbatim: "\((step.rawValue + 1).formatted()) / \(Step.allCases.count.formatted())")
                .font(.footnote.weight(.medium).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("firstRun.progress \(step.rawValue + 1) \(Step.allCases.count)"))
        .accessibilityIdentifier("firstRun.progress")
    }

    private var navigationButtons: some View {
        HStack(spacing: isTV ? 18 : 10) {
            if step != .recommendations {
                navigationButton("common.back", action: .back, symbol: "chevron.backward", perform: goBack)
                    #if os(macOS) || os(iOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            navigationButton(step == .playback ? "common.done" : "firstRun.next", action: .advance,
                             symbol: step == .playback ? "checkmark" : "chevron.forward", perform: goForward)
                #if os(macOS) || os(iOS)
                .keyboardShortcut(.defaultAction)
                #endif
        }
    }

    private func navigationButton(_ title: LocalizedStringKey, action: NavigationAction,
                                  symbol: String? = nil, perform: @escaping () -> Void) -> some View {
        let isAdvance = action == .advance
        return Button(action: perform) {
            HStack(spacing: 9) {
                if action == .back, let symbol { Image(systemName: symbol).accessibilityHidden(true) }
                Text(title)
                if isAdvance, let symbol { Image(systemName: symbol).accessibilityHidden(true) }
            }
            .font(.headline.weight(isAdvance ? .semibold : .medium))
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
        #if os(tvOS)
        .focused($navigationFocus, equals: action)
        #endif
        .accessibilityIdentifier("firstRun.button.\(action.rawValue)")
    }

    private func goBack() {
        guard let previous = Step(rawValue: step.rawValue - 1) else { return }
        move(to: previous)
    }

    private func goForward() {
        if let next = Step(rawValue: step.rawValue + 1) {
            move(to: next)
        } else {
            onFinish(draft)
        }
    }

    private func move(to next: Step) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            step = next
        }
        #if os(tvOS)
        if navigationFocus == .back, next == .recommendations { navigationFocus = .advance }
        #endif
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
        case .spoilerProtection: "settings.appearance.spoiler"
        case .themeSongs: "settings.playback.themeSongs"
        case .rememberTracks: "settings.playback.rememberTracks"
        case .autoplayNextEpisode: "settings.playback.autoplayNextEp"
        case .autoSkipIntro: "settings.playback.autoSkipIntro"
        case .haptics: "settings.playback.haptics"
        case .losslessAudio: "settings.playback.preferLossless"
        case .upscaling: "settings.playback.enhancedUpscaling"
        }
    }

    var subtitle: LocalizedStringKey {
        switch self {
        case .systemTheme: "firstRun.setting.systemTheme.subtitle"
        case .spoilerProtection: "firstRun.setting.spoiler.subtitle"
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
