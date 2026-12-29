import SwiftUI

/// upstream #194: which player controls show, and in what order. Built like Customize Home: a click on
/// a control picks it up and a click on another drops it there, the switch beside it shows or hides it,
/// and hidden controls sink below the divider. Each platform lists only the controls it has.
struct PlayerControlsSettingsView: View {
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass
    @State private var moving: Moving?
    #if os(iOS)
    // Keep the cell under the finger until the native switch has finished moving.
    // The preference itself is written immediately, even if the page closes.
    @State private var orderBeforeToggle: PlayerControlsLayout?
    @State private var switchRevision = 0
    #endif

    private struct Moving: Equatable {
        let group: PlayerControlGroup
        let control: PlayerControl
    }

    private var prefs: PlaybackPreferences { dependencies.playbackPreferences }

    private var hInset: CGFloat { hSizeClass == .compact ? 16 : 50 }

    var body: some View {
        content
        .hidesNavigationBarChrome()
        .hidesShellTabBar()
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: switchRevision)
        .task(id: switchRevision) {
            guard orderBeforeToggle != nil else { return }
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { orderBeforeToggle = nil }
        }
        #endif
    }

    @ViewBuilder
    private var content: some View {
        #if os(iOS)
        MobileSettingsForm(title: "settings.playerControls.title") {
            Section {
                Button("home.customize.resetDefaults", systemImage: "arrow.counterclockwise", action: restoreDefaults)
                    .mobileSettingsRow()
            } footer: {
                Text(moving != nil ? "home.customize.moveTip" : "playerControls.description")
            }
            ForEach(Self.groups, id: \.self) { group in
                groupSection(group)
            }
            Text("playerControls.prompts")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .listRowBackground(Color.clear)
        }
        #elseif os(tvOS)
        TVSettingsPage(title: Text("settings.playerControls.title")) {
            Button("home.customize.resetDefaults", systemImage: "arrow.counterclockwise", action: restoreDefaults)
                .buttonStyle(TVSettingsActionStyle())
            // Keep the first row in place when the shorter move hint appears.
            ZStack(alignment: .topLeading) {
                Text("playerControls.description")
                    .opacity(moving == nil ? 1 : 0)
                    .accessibilityHidden(moving != nil)
                if moving != nil { Text("home.customize.moveTip") }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 22)
            ForEach(Self.groups, id: \.self) { group in
                groupSection(group)
            }
            Text("playerControls.prompts")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 22)
        }
        .onExitCommandIfEnabled(moving != nil) { moving = nil }
        #else
        ScrollView {
            VStack(spacing: 28) {
                header
                ForEach(Self.groups, id: \.self) { group in
                    groupSection(group)
                }
                Text("playerControls.prompts")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, hInset)
            }
            .padding(.vertical, 40)
        }
        #endif
    }

    // MARK: - Platform

    #if os(tvOS)
    private static let groups: [PlayerControlGroup] = [.transport, .live]
    #else
    private static let groups: [PlayerControlGroup] = [.transport, .topBar, .gestures]
    #endif

    /// Controls this device's player can draw at all.
    private static func isOffered(_ control: PlayerControl) -> Bool {
        switch control {
        #if os(tvOS)
        case .pip, .multiview: return true
        #else
        case .pip, .multiview: return false
        #endif
        #if os(iOS)
        case .restart, .picture: return false
        case .rotationLock: return PlayerOrientation.isPhone
        case .playbackHaptics: return PlaybackHaptics.isPhone
        #else
        case .playbackHaptics: return false
        #endif
        #if os(macOS)
        case .details: return false
        #endif
        default: return true
        }
    }

    private static func title(for group: PlayerControlGroup) -> LocalizedStringKey {
        switch group {
        #if os(tvOS)
        case .transport: "playerControls.section.transport"
        #else
        case .transport: "playerControls.section.controls"
        #endif
        case .live: "tab.liveTV"
        case .topBar: "playerControls.section.topBar"
        case .gestures: "playerControls.section.gestures"
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 8) {
                Text("settings.playerControls.title")
                    .font(.title3)
                    .fontWeight(.semibold)

                Text(moving != nil ? "home.customize.moveTip" : "playerControls.description")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            FocusableTile(action: restoreDefaults) { isFocused in
                Label("home.customize.resetDefaults", systemImage: "arrow.counterclockwise")
                    .font(.subheadline)
                    .foregroundStyle(isFocused ? .primary : .secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(
                        Capsule().fill(isFocused ? Color.Theme.focusFill : Color.Theme.restFill)
                    )
            }
        }
        .padding(.horizontal, hInset)
    }

    private func restoreDefaults() {
        moving = nil
        #if os(iOS)
        orderBeforeToggle = nil
        #endif
        withAnimation(.easeInOut(duration: 0.25)) {
            prefs.playerControls = prefs.playerControls.restoringDefaults()
        }
    }

    // MARK: - Groups

    @ViewBuilder
    private func groupSection(_ group: PlayerControlGroup) -> some View {
        #if os(iOS)
        let layout = orderBeforeToggle ?? prefs.playerControls
        let entries = layout.entries(in: group).filter { Self.isOffered($0.control) }
        let firstHidden = entries.first { !$0.isVisible }?.control
        Section {
            ForEach(entries, id: \.control) { entry in
                if entry.control == firstHidden {
                    Text("home.customize.inactive")
                        .font(.footnote).foregroundStyle(.secondary).mobileSettingsRow()
                }
                controlRow(entry.control, in: group, isVisible: prefs.playerControls.isVisible(entry.control, in: group))
                if entry.isVisible {
                    diagnosticsRowIfNeeded(below: entry.control, in: group)
                }
            }
        } header: {
            Text(Self.title(for: group)).textCase(nil)
        }
        #else
        let entries = prefs.playerControls.entries(in: group).filter { Self.isOffered($0.control) }
        let visible = entries.filter(\.isVisible)
        let hidden = entries.filter { !$0.isVisible }
        #if os(tvOS)
        if !visible.isEmpty {
            TVSettingsGroup(Self.title(for: group), separatorLeading: 72) {
                ForEach(visible, id: \.control) { entry in
                    televisionRow(entry.control, in: group, isVisible: true)
                    diagnosticsRowIfNeeded(below: entry.control, in: group)
                }
            }
        }
        if !hidden.isEmpty {
            // Never lose the Movies / Live TV heading if all of its switches are off.
            TVSettingsGroup(visible.isEmpty ? Self.title(for: group) : "home.customize.inactive", separatorLeading: 72) {
                ForEach(hidden, id: \.control) { entry in
                    televisionRow(entry.control, in: group, isVisible: false)
                }
            }
        }
        #else
        VStack(spacing: 6) {
            Text(Self.title(for: group))
                .font(.headline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, hInset)
                .padding(.bottom, 4)

            ForEach(visible, id: \.control) { entry in
                controlRow(entry.control, in: group, isVisible: true)
                diagnosticsRowIfNeeded(below: entry.control, in: group)
            }

            if !hidden.isEmpty {
                inactiveDivider
                ForEach(hidden, id: \.control) { entry in
                    controlRow(entry.control, in: group, isVisible: false)
                }
            }
        }
        #endif
        #endif
    }

    /// The mode belongs to the device and is configured under the first visible diagnostics button.
    @ViewBuilder
    private func diagnosticsRowIfNeeded(below control: PlayerControl, in group: PlayerControlGroup) -> some View {
        if control == .stats,
           Self.groups.first(where: { prefs.playerControls.isVisible(.stats, in: $0) }) == group {
            let title: LocalizedStringKey = "settings.playback.engineDiagnostics.mode.title"
            let subtitle: LocalizedStringKey = "settings.playback.engineDiagnostics.mode.subtitle"
            let selection = Binding(get: { prefs.engineDiagnosticsMode }, set: { prefs.engineDiagnosticsMode = $0 })
            #if os(macOS)
            Picker(selection: selection) {
                ForEach(EngineDiagnosticsMode.allCases, id: \.self) { mode in
                    Text(verbatim: mode.localizedLabel).tag(mode)
                }
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        DeviceScopeMark()
                    }
                } icon: {
                    Image(systemName: "waveform.path.ecg").foregroundStyle(.tint)
                }
            }
            .pickerStyle(.menu)
            .padding(.horizontal, hInset)
            .padding(.vertical, 10)
            #else
            ValuePickerRow(
                icon: "waveform.path.ecg",
                title: title,
                subtitle: subtitle,
                options: EngineDiagnosticsMode.allCases,
                selection: selection,
                label: \.localizedLabel
            )
            .settingsValueScope(.device)
            #endif
        }
    }

    // MARK: - Row

    #if os(tvOS)
    @ViewBuilder
    private func televisionRow(_ control: PlayerControl, in group: PlayerControlGroup, isVisible: Bool) -> some View {
        let isMoving = moving == Moving(group: group, control: control)
        let title = Text(Self.label(for: control))
        let label = HStack(spacing: 16) {
            Image(systemName: Self.symbol(for: control))
                .font(.body.weight(.medium))
                .frame(width: 34)
                .accessibilityHidden(true)
            title.fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if isVisible && group.isReorderable {
                Image(systemName: isMoving ? "arrow.up.arrow.down" : "line.3.horizontal")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(isVisible ? .primary : .secondary)
        .multilineTextAlignment(.leading)

        if isVisible && group.isReorderable {
            HStack(spacing: 16) {
                Button { handleTap(control, in: group) } label: {
                    label
                        .padding(.horizontal, 22)
                        .padding(.vertical, 16)
                        .contentShape(Rectangle())
                        .background(.primary.opacity(isMoving ? 0.1 : 0), in: .rect(cornerRadius: 16))
                }
                .buttonStyle(SettingsTileButtonStyle())
                .accessibilityValue(isMoving ? Text("home.customize.moving") : Text(""))
                .accessibilityIdentifier("tv.settings.playerControls.move.\(group.rawValue).\(control.rawValue)")
                RowToggleButton(isOn: isVisible, label: title) { toggle(control, in: group) }
                    .padding(.trailing, 14)
                    .accessibilityIdentifier("tv.settings.playerControls.show.\(group.rawValue).\(control.rawValue)")
            }
            .focusSection()
        } else {
            Toggle(isOn: Binding(get: { isVisible }, set: { value in
                if value != isVisible { toggle(control, in: group) }
            })) { label }
            .toggleStyle(TVSettingsSwitchStyle())
            .accessibilityLabel(title)
            .accessibilityIdentifier("tv.settings.playerControls.show.\(group.rawValue).\(control.rawValue)")
        }
    }
    #else
    private var inactiveDivider: some View {
        HStack(spacing: 12) {
            Text("home.customize.inactive")
                .font(.caption)
                .foregroundStyle(.tertiary)
            Rectangle()
                .fill(Color.Theme.restFillStrong)
                .frame(height: 1)
        }
        .padding(.horizontal, 22)
        .padding(.top, 18)
        .padding(.bottom, 2)
    }

    /// Two focus targets per row, as on Customize Home: the body moves (or, hidden, shows) the control,
    /// the switch shows or hides it. For fixed controls the body toggles too.
    private func controlRow(_ control: PlayerControl, in group: PlayerControlGroup, isVisible: Bool) -> some View {
        let isMoving = moving == Moving(group: group, control: control)
        return HStack(spacing: 16) {
            FocusableTile(isHighlighted: isMoving, action: {
                if isVisible && group.isReorderable {
                    handleTap(control, in: group)
                } else {
                    toggle(control, in: group)
                }
            }) { isFocused in
                tile(control, isFocused: isFocused, isMoving: isMoving, isVisible: isVisible)
            }

            RowToggleButton(isOn: isVisible, label: Text(Self.label(for: control))) {
                toggle(control, in: group)
            }
            #if os(iOS)
            .frame(minHeight: 44)
            .accessibilityIdentifier("playerControls.show.\(group.rawValue).\(control.rawValue)")
            #endif
        }
        #if os(iOS)
        .mobileSettingsRow()
        #else
        .padding(.horizontal, hInset)
        #endif
    }

    private func tile(_ control: PlayerControl, isFocused: Bool, isMoving: Bool, isVisible: Bool) -> some View {
        HStack(spacing: 20) {
            Image(systemName: Self.symbol(for: control))
                .font(.title3)
                .frame(width: 44)
                .foregroundStyle(isVisible ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))

            Text(Self.label(for: control))
                .font(.body)
                .foregroundStyle(isVisible ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))

            Spacer()

            if isMoving {
                Text("home.customize.moving")
                    .font(.caption)
                    .foregroundStyle(.tint)
            }
        }
        #if os(iOS)
        .padding(.vertical, 5)
        .background(.primary.opacity(isMoving ? 0.08 : 0), in: .rect(cornerRadius: 8))
        .contentShape(Rectangle())
        #else
        .padding(.vertical, 14)
        .padding(.horizontal, 20)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(background(isFocused: isFocused, isMoving: isMoving, isVisible: isVisible))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(isMoving ? AnyShapeStyle(.tint.opacity(0.6)) : AnyShapeStyle(Color.clear), lineWidth: 2)
        )
        .focusStroke(cornerRadius: 12, isFocused: isFocused)
        #endif
    }

    private func background(isFocused: Bool, isMoving: Bool, isVisible: Bool) -> AnyShapeStyle {
        if isMoving { return AnyShapeStyle(TintShapeStyle.tint.opacity(0.12)) }
        if isFocused { return AnyShapeStyle(Color.Theme.focusFill) }
        return AnyShapeStyle(isVisible ? Color.Theme.restFill : Color.Theme.restFillFaint)
    }
    #endif

    // MARK: - Actions

    private func handleTap(_ control: PlayerControl, in group: PlayerControlGroup) {
        #if os(iOS)
        orderBeforeToggle = nil
        #endif
        guard let picked = moving, picked.group == group else {
            withAnimation(.easeInOut(duration: 0.2)) { moving = Moving(group: group, control: control) }
            return
        }
        if picked.control != control,
           let target = prefs.playerControls.visibleControls(in: group).firstIndex(of: control) {
            withAnimation(.easeInOut(duration: 0.25)) {
                prefs.playerControls.move(picked.control, toVisibleIndex: target, in: group)
            }
        }
        withAnimation(.easeInOut(duration: 0.2)) { moving = nil }
    }

    private func toggle(_ control: PlayerControl, in group: PlayerControlGroup) {
        #if os(iOS)
        if orderBeforeToggle == nil { orderBeforeToggle = prefs.playerControls }
        moving = nil
        switchRevision += 1
        let visible = prefs.playerControls.isVisible(control, in: group)
        withAnimation(.snappy(duration: 0.25)) {
            prefs.playerControls.setVisible(!visible, control, in: group)
        }
        #else
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            moving = nil
            let visible = prefs.playerControls.isVisible(control, in: group)
            prefs.playerControls.setVisible(!visible, control, in: group)
        }
        #endif
    }

    // MARK: - Labels

    static func label(for control: PlayerControl) -> String {
        switch control {
        case .restart: String(localized: "player.restart", defaultValue: "Restart")
        case .episodes: String(localized: "player.episodes", defaultValue: "Episodes")
        #if os(iOS)
        case .chapters: String(localized: "player.scenes", defaultValue: "Scenes")
        #else
        case .chapters: String(localized: "player.chapters", defaultValue: "Chapters")
        #endif
        case .audio: String(localized: "player.audio", defaultValue: "Audio")
        case .subtitles: String(localized: "player.subtitles", defaultValue: "Subtitles")
        case .quality: String(localized: "settings.playback.quality", defaultValue: "Streaming Quality")
        case .speed: String(localized: "playerControls.control.speed", defaultValue: "Playback Speed")
        case .picture: String(localized: "playerControls.control.picture", defaultValue: "Picture Mode")
        case .upscaling: String(localized: "settings.playback.enhancedUpscaling", defaultValue: "Enhanced Upscaling")
        case .pip: String(localized: "player.pip", defaultValue: "Picture in Picture")
        case .multiview: String(localized: "multiview.button", defaultValue: "Multiview")
        case .stats: String(localized: "settings.playback.engineDiagnostics.title", defaultValue: "Engine Diagnostics")
        case .musicRecognition: String(localized: "recognition.action")
        case .playbackHaptics: String(localized: "player.haptics")
        case .details: String(localized: "player.details")
        case .rotationLock: String(localized: "playerControls.control.rotationLock", defaultValue: "Rotation Lock")
        case .childLock: String(localized: "player.lock.engage", defaultValue: "Lock controls")
        case .airPlay: String(localized: "playerControls.control.airPlay", defaultValue: "AirPlay")
        case .brightnessSwipe: String(localized: "playerControls.control.brightnessSwipe", defaultValue: "Brightness (swipe on the left edge)")
        case .volumeSwipe: String(localized: "playerControls.control.volumeSwipe", defaultValue: "Volume (swipe on the right edge)")
        }
    }

    /// The glyph the player itself draws for the control, so the list reads like the bar.
    static func symbol(for control: PlayerControl) -> String {
        switch control {
        case .restart: "arrow.counterclockwise"
        case .episodes: "list.bullet"
        case .chapters: "rectangle.split.3x1"
        case .audio: "speaker.wave.2"
        case .subtitles: "captions.bubble"
        case .quality: "dial.medium"
        case .speed: "gauge.with.needle"
        case .picture: "rectangle.ratio.16.to.9"
        case .upscaling: "wand.and.sparkles"
        case .pip: "pip.enter"
        case .multiview: "rectangle.split.2x2"
        case .stats: "info.circle"
        case .musicRecognition: "music.note"
        case .playbackHaptics: "iphone.radiowaves.left.and.right"
        case .details: "text.alignleft"
        case .rotationLock: "lock.rotation"
        case .childLock: "lock.fill"
        case .airPlay: "airplayvideo"
        case .brightnessSwipe: "sun.max.fill"
        case .volumeSwipe: "speaker.wave.2.fill"
        }
    }
}
