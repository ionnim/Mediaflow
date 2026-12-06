import SwiftUI

struct AppearanceSettingsView: View {

    @Environment(\.dependencies) private var dependencies
    @Environment(\.appState) private var appState
    #if os(iOS)
    @Environment(\.colorScheme) private var colorScheme
    #endif
    @State private var confirmHideReveals = false

    private var appearance: AppearancePreferences { dependencies.appearancePreferences }
    private var playback: PlaybackPreferences { dependencies.playbackPreferences }
    private var effectiveTheme: ResolvedAppearanceTheme { appearance.resolvedTheme }

    var body: some View {
        content
        // Inline largeTitle only; floating nav-title otherwise sits behind scroll content. Matches PlaybackSettingsView.
        .hidesNavigationBarChrome()
        .alert(
            Text("settings.appearance.spoilerHideReveals.confirm.title", bundle: .main),
            isPresented: $confirmHideReveals
        ) {
            Button("settings.appearance.spoilerHideReveals.confirm.action", role: .destructive) {
                dependencies.spoilerRevealMemory.hideAll(userID: appState.activeUser?.id ?? "")
            }
            Button("common.cancel", role: .cancel) {}
        } message: {
            Text("settings.appearance.spoilerHideReveals.confirm.message", bundle: .main)
        }
    }

    @ViewBuilder
    private var content: some View {
        #if os(iOS)
        MobileSettingsForm(title: "settings.appearance.title") {
            interfaceAppearanceSection
            Section { personalizationRows }
            cardsSection
            detailPagesSection
            spoilersSection
            systemSection
        }
        #elseif os(tvOS)
        TVSettingsPage(title: Text("settings.appearance.title")) {
            TVSettingsGroup { personalizationRows }
            cardsSection
            detailPagesSection
            spoilersSection
            systemSection
        }
        #else
        ScrollView {
            VStack(spacing: 32) {
                Text(String(
                    localized: "settings.appearance.title",
                    defaultValue: "Appearance"
                ))
                .font(.largeTitle)
                .fontWeight(.bold)
                .frame(maxWidth: .infinity)

                header
                VStack(spacing: 4) { personalizationRows }
                cardsSection
                detailPagesSection
                spoilersSection
                systemSection
            }
            .screenContentInset()
        }
        #endif
    }

    #if os(iOS)
    private var interfaceAppearanceSection: some View {
        Section {
            HStack(alignment: .top, spacing: 16) {
                appearanceChoice(.light, title: "appearance.scheme.light", image: "AppearancePreviewLight")
                appearanceChoice(.dark, title: "appearance.scheme.dark", image: "AppearancePreviewDark")
            }
            .padding(.vertical, 16)
            .frame(maxWidth: 360)
            .frame(maxWidth: .infinity)
            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
            .mobileSettingsRow()

            Toggle("appearance.scheme.automatic", isOn: Binding(
                get: { appearance.interfaceAppearance == .automatic },
                set: { automatic in
                    let current: InterfaceAppearance = colorScheme == .dark ? .dark : .light
                    appearance.interfaceAppearance = automatic ? .automatic : current
                }
            ))
            .mobileSettingsSwitch()
            .mobileSettingsRow()
            .accessibilityIdentifier("appearance.scheme.automatic")
        } header: {
            Text("appearance.scheme.title").textCase(nil)
        }
    }

    private func appearanceChoice(_ choice: InterfaceAppearance, title: LocalizedStringKey, image: String) -> some View {
        let isSelected = choice.colorScheme == colorScheme
        return Button {
            appearance.interfaceAppearance = choice
        } label: {
            VStack(spacing: 10) {
                Image(image)
                    .resizable()
                    .scaledToFit()
                    .frame(height: 154)
                    .clipShape(.rect(cornerRadius: 10))
                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.10)) }
                    .accessibilityHidden(true)
                Text(title)
                    .multilineTextAlignment(.center)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("appearance.scheme.\(choice.rawValue)")
    }
    #endif

    @ViewBuilder
    private func group<Content: View>(_ title: LocalizedStringKey,
                                      @ViewBuilder content: () -> Content) -> some View {
        #if os(iOS)
        Section { content() } header: { Text(title).textCase(nil) }
        #elseif os(tvOS)
        TVSettingsGroup(title, rows: content)
        #else
        VStack(alignment: .leading, spacing: 4) {
            SettingsSectionHeader(title, topPadding: 0)
            content()
        }
        #endif
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 12) {
            Image(systemName: "paintpalette.fill")
                .font(.system(size: 44))
                .foregroundStyle(.tint)

            Text(String(
                localized: "settings.appearance.subtitle",
                defaultValue: "Customize cards, accent color, and background."
            ))
            .font(.body)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 720)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Cards

    private var cardsSection: some View {
        group("settings.appearance.section.cards") {

            // Sodalite#136. Off by default: a poster is a title rather than the thing being
            // watched, and on a Favourites row, where most series are partly watched, a capsule
            // under every one of them is noise with nothing to resume. The episode card is not
            // affected, it always draws progress.
            SettingsToggleRow(
                icon: "rectangle.bottomthird.inset.filled",
                title: "settings.appearance.posterProgress",
                subtitle: "settings.appearance.posterProgress.subtitle",
                value: Binding(get: { appearance.showPosterProgress },
                               set: { appearance.showPosterProgress = $0 })
            )

            // Sodalite#79. Off by default: the resolution pill is free, but filling in the picture
            // and sound pills costs a MediaStreams round trip per row.
            SettingsToggleRow(
                icon: "4k.tv",
                title: "settings.appearance.posterBadges",
                subtitle: "settings.appearance.posterBadges.subtitle",
                value: Binding(get: { appearance.showPosterBadges },
                               set: { appearance.showPosterBadges = $0 })
            )

            #if !os(iOS)
            // Sodalite#48. Off by default, see AppearancePreferences.showPosterRating.
            SettingsToggleRow(
                icon: "star.circle",
                title: "settings.appearance.posterRating",
                subtitle: "settings.appearance.posterRating.subtitle",
                value: Binding(get: { appearance.showPosterRating },
                               set: { appearance.showPosterRating = $0 })
            )
            #endif

            // Sodalite#84. Off by default: most library images have the library's name burnt in,
            // and ours on top makes two captions. On for viewers whose images carry no text.
            SettingsToggleRow(
                icon: "textformat",
                title: "settings.appearance.libraryNames",
                subtitle: "settings.appearance.libraryNames.subtitle",
                value: Binding(get: { appearance.showLibraryNames },
                               set: { appearance.showLibraryNames = $0 })
            )
        }
    }

    /// Theme music is a playback preference, but what it changes is how a detail page behaves, so it
    /// is set here next to the page's other choices.
    private var detailPagesSection: some View {
        group("settings.playback.section.detailPages") {

            // Sodalite#145. On by default, unlike the poster corners above: a detail page already
            // holds the streams these read, so the pills cost no request.
            SettingsToggleRow(
                icon: "tag",
                title: "settings.appearance.detailBadges",
                subtitle: "settings.appearance.detailBadges.subtitle",
                value: Binding(get: { appearance.showDetailBadges },
                               set: { appearance.showDetailBadges = $0 })
            )

            SettingsToggleRow(
                icon: "music.note",
                title: "settings.playback.themeSongs",
                subtitle: "settings.playback.themeSongs.subtitle",
                value: Binding(
                    get: { playback.playThemeSongs },
                    set: {
                        playback.playThemeSongs = $0
                        dependencies.themeSongPlayer.evaluate()
                    }
                )
            )
        }
    }

    private var spoilersSection: some View {
        group("settings.appearance.section.spoilers") {

            // Sodalite#50. The sub-rows stay visible while protection is off: this screen has
            // no conditional rows, and rows appearing under the focused one is a tvOS focus hazard.
            SettingsToggleRow(
                icon: "eye.slash",
                title: "settings.appearance.spoiler",
                subtitle: "settings.appearance.spoiler.subtitle",
                value: Binding(get: { appearance.spoilerProtectionEnabled },
                               set: { appearance.spoilerProtectionEnabled = $0 })
            )

            SettingsToggleRow(
                icon: "tv",
                title: "settings.appearance.spoilerEpisodes",
                subtitle: "settings.appearance.spoilerEpisodes.subtitle",
                value: Binding(get: { appearance.spoilerHideEpisodes },
                               set: { appearance.spoilerHideEpisodes = $0 })
            )

            SettingsToggleRow(
                icon: "film",
                title: "settings.appearance.spoilerMovies",
                subtitle: "settings.appearance.spoilerMovies.subtitle",
                value: Binding(get: { appearance.spoilerHideMovies },
                               set: { appearance.spoilerHideMovies = $0 })
            )

            SettingsToggleRow(
                icon: "textformat",
                title: "settings.appearance.spoilerEpisodeTitles",
                subtitle: "settings.appearance.spoilerEpisodeTitles.subtitle",
                value: Binding(get: { appearance.spoilerHideEpisodeTitles },
                               set: { appearance.spoilerHideEpisodeTitles = $0 })
            )

            hideRevealsRow
        }
    }

    /// Sodalite#222. Same shape as the clear row in Cached Data. Last in the section, so on tvOS a
    /// disabled row never leaves the section without a focus target.
    private var hideRevealsRow: some View {
        let prefix = "\(appState.activeUser?.id ?? "")|"
        let hasReveals = dependencies.spoilerRevealMemory.revealedKeys.contains { $0.hasPrefix(prefix) }
        #if os(iOS)
        return MobileSettingsAction(icon: "eye.slash.circle", title: "settings.appearance.spoilerHideReveals",
                                    subtitle: "settings.appearance.spoilerHideReveals.subtitle") {
            confirmHideReveals = true
        }
        .disabled(!hasReveals)
        #else
        return Button { confirmHideReveals = true } label: {
            HStack(spacing: 28) {
                Image(systemName: "eye.slash.circle")
                    .font(.title2)
                    .frame(width: 56, alignment: .center)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("settings.appearance.spoilerHideReveals", bundle: .main)
                        .font(.body)
                        .fontWeight(.medium)
                    Text("settings.appearance.spoilerHideReveals.subtitle", bundle: .main)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(20)
        }
        .buttonStyle(SettingsTileButtonStyle())
        .disabled(!hasReveals)
        .opacity(hasReveals ? 1 : 0.4)
        #endif
    }

    /// Surfaces outside the app: the Top Shelf and the system's Now Playing.
    private var systemSection: some View {
        group("settings.appearance.section.system") {

            #if os(tvOS)
            // The row can show another household member's Continue Watching, because the shelf
            // extension is stuck on the Default user (Apple bug, see TopShelfEnabled).
            SettingsToggleRow(
                icon: "menubar.dock.rectangle",
                title: "settings.appearance.topShelf",
                subtitle: "settings.appearance.topShelf.subtitle",
                value: Binding(get: { appearance.showTopShelfRow },
                               set: { appearance.showTopShelfRow = $0 })
            )
            .settingsValueScope(.device)

            // A shelf cell is around 800pt wide, and an episode still is capped at the server's
            // image-extraction width. The shelf keeps its own artwork choice.
            ValuePickerRow(
                icon: "photo.on.rectangle",
                title: "settings.appearance.topShelfImage",
                subtitle: "settings.appearance.topShelfImage.subtitle",
                options: AppearancePreferences.ContinueWatchingImage.allCases,
                selection: Binding(get: { appearance.topShelfImage },
                                   set: { appearance.topShelfImage = $0 }),
                label: { $0.title }
            )
            .settingsValueScope(.device)
            #endif

            SettingsToggleRow(
                icon: "music.note.tv",
                title: "settings.appearance.nowPlayingPoster",
                subtitle: "settings.appearance.nowPlayingPoster.subtitle",
                value: Binding(get: { appearance.nowPlayingUsesSeriesPoster },
                               set: { appearance.nowPlayingUsesSeriesPoster = $0 })
            )
        }
    }

    @ViewBuilder
    private var personalizationRows: some View {
        NavigationLink {
            AccentColorPickerView()
                .themedNavigationDestination()
        } label: {
            AppearanceNavigationRow(
                icon: "paintpalette.fill",
                title: String(localized: "appearance.accentPicker.title",
                              defaultValue: "Accent Color"),
                value: effectiveTheme.accent.title
            ) {
                Circle()
                    .fill(effectiveTheme.palette.control.color)
                    .frame(width: 36, height: 36)
                    .overlay(Circle().stroke(Color.Theme.hairline, lineWidth: 1))
            }
        }
        #if os(iOS)
        .mobileSettingsRow()
        #else
        .buttonStyle(SettingsTileButtonStyle())
        #endif

        #if !os(iOS)
        NavigationLink {
            BackgroundPickerView()
                .themedNavigationDestination()
        } label: {
            AppearanceNavigationRow(
                icon: "rectangle.inset.filled",
                title: String(localized: "appearance.backgroundPicker.title",
                              defaultValue: "Background"),
                value: effectiveTheme.background.title
            ) {
                AppBackgroundView(style: effectiveTheme.background)
                .frame(width: 52, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(Color.Theme.hairline, lineWidth: 1)
                }
            }
        }
        .buttonStyle(SettingsTileButtonStyle())
        #endif
    }
}

private struct AppearanceNavigationRow<Preview: View>: View {
    let icon: String
    let title: String
    let value: String
    @ViewBuilder let preview: () -> Preview

    var body: some View {
        HStack(spacing: 20) {
            Image(systemName: icon)
                .font(.title3)
                .frame(width: 34)
                .foregroundStyle(.tint)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.body)
                    .fontWeight(.medium)
                Text(value)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()
            preview()
            #if !os(iOS)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            #endif
        }
        #if !os(iOS)
        .padding(20)
        #endif
        .contentShape(Rectangle())
    }
}
