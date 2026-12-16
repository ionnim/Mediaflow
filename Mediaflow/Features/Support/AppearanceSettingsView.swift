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
            carouselSection
            cardsSection
            detailPagesSection
            spoilersSection
            systemSection
        }
        #elseif os(tvOS)
        TVSettingsPage(title: Text("settings.appearance.title")) {
            TVSettingsGroup { backgroundRow }
            carouselSection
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
                backgroundRow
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
    private var usesTabletPreviews: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private var interfaceAppearanceSection: some View {
        Section {
            HStack(alignment: .top, spacing: 16) {
                appearanceChoice(.light, title: "appearance.scheme.light", image: "AppearancePreviewLight")
                appearanceChoice(.dark, title: "appearance.scheme.dark", image: "AppearancePreviewDark")
            }
            .padding(.vertical, 16)
            .frame(maxWidth: usesTabletPreviews ? 600 : 360)
            .frame(maxWidth: .infinity)
            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
            .mobileSettingsRow()

            Toggle("appearance.scheme.automatic", isOn: Binding(
                get: { appearance.interfaceAppearance == .automatic },
                set: { automatic in
                    appearance.interfaceAppearance = automatic ? .automatic : InterfaceAppearance(fixed: colorScheme)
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
                    .frame(maxHeight: usesTabletPreviews ? 196 : 154)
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
                defaultValue: "Customize cards and background."
            ))
            .font(.body)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 720)
        }
        .frame(maxWidth: .infinity)
    }

    #if os(iOS) || os(tvOS)
    private var carouselSection: some View {
        @Bindable var device = dependencies.devicePreferences
        return group("home.customize.carousel") {
            SettingsToggleRow(
                icon: "leaf",
                title: "settings.appearance.carouselEnergySaving",
                subtitle: "settings.appearance.carouselEnergySaving.subtitle",
                value: $device.carouselEnergySaving
            )
            .settingsValueScope(.device)
            .accessibilityIdentifier("settings.appearance.carouselEnergySaving")
        }
    }
    #endif

    // MARK: - Cards

    private var cardsSection: some View {
        group("settings.appearance.section.cards") {

            // upstream #136. Off by default: a poster is a title rather than the thing being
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

            // upstream #79. Off by default: the resolution pill is free, but filling in the picture
            // and sound pills costs a MediaStreams round trip per row.
            SettingsToggleRow(
                icon: "4k.tv",
                title: "settings.appearance.posterBadges",
                subtitle: "settings.appearance.posterBadges.subtitle",
                value: Binding(get: { appearance.showPosterBadges },
                               set: { appearance.showPosterBadges = $0 })
            )

            #if !os(iOS)
            // upstream #48. Off by default, see AppearancePreferences.showPosterRating.
            SettingsToggleRow(
                icon: "star.circle",
                title: "settings.appearance.posterRating",
                subtitle: "settings.appearance.posterRating.subtitle",
                value: Binding(get: { appearance.showPosterRating },
                               set: { appearance.showPosterRating = $0 })
            )
            #endif

            // upstream #84. Off by default: most library images have the library's name burnt in,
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

            // upstream #145. On by default, unlike the poster corners above: a detail page already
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
        @Bindable var preferences = appearance
        return group("settings.appearance.section.spoilers") {
            spoilerToggle(
                icon: "tv",
                title: "settings.appearance.spoilerEpisodes",
                subtitle: "settings.appearance.spoilerEpisodes.subtitle",
                value: $preferences.spoilerHideEpisodes
            )

            spoilerToggle(
                icon: "film",
                title: "settings.appearance.spoilerMovies",
                subtitle: "settings.appearance.spoilerMovies.subtitle",
                value: $preferences.spoilerHideMovies
            )

            spoilerToggle(
                icon: "textformat",
                title: "settings.appearance.spoilerEpisodeTitles",
                subtitle: "settings.appearance.spoilerEpisodeTitles.subtitle",
                value: $preferences.spoilerHideEpisodeTitles
            )

            spoilerToggle(
                icon: "text.bubble",
                title: "settings.appearance.spoilerReviews",
                subtitle: "settings.appearance.spoilerReviews.subtitle",
                value: $preferences.spoilerHideReviews
            )
            .accessibilityIdentifier("settings.appearance.spoilerReviews")

            hideRevealsRow
        }
    }

    @ViewBuilder
    private func spoilerToggle(icon: String, title: LocalizedStringKey, subtitle: LocalizedStringKey,
                               value: Binding<Bool>) -> some View {
        #if os(macOS)
        Toggle(isOn: value) {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.body.weight(.medium))
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } icon: {
                Image(systemName: icon)
                    .frame(width: 40)
                    .foregroundStyle(.tint)
            }
        }
        .toggleStyle(.switch)
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .background(Color.Theme.restFillFaint, in: .rect(cornerRadius: 16))
        #else
        SettingsToggleRow(icon: icon, title: title, subtitle: subtitle, value: value)
        #endif
    }

    /// upstream #222. Same shape as the clear row in Cached Data. Last in the section, so on tvOS a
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

    #if !os(iOS)
    private var backgroundRow: some View {
        NavigationLink {
            BackgroundPickerView()
                .themedNavigationDestination()
        } label: {
            AppearanceNavigationRow(
                icon: "rectangle.inset.filled",
                title: String(localized: "appearance.backgroundPicker.title",
                              defaultValue: "Background"),
                value: appearance.backgroundStyle.title
            ) {
                AppBackgroundView(style: appearance.backgroundStyle)
                .frame(width: 52, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7)
                        .stroke(Color.Theme.hairline, lineWidth: 1)
                }
            }
        }
        .buttonStyle(SettingsTileButtonStyle())
    }
    #endif
}

#if !os(iOS)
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
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .contentShape(Rectangle())
    }
}
#endif
