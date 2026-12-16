import SwiftUI

enum BackgroundPickerLayout {
    static let tvOSColumnCount = 2
    static let columnSpacing: CGFloat = 24
    static let previewAspectRatio: CGFloat = 16.0 / 9.0
    static let tvOSMetadataHeight: CGFloat = 100
    static let iOSMetadataHeight: CGFloat = 54

    #if os(tvOS)
    static let metadataHeight = tvOSMetadataHeight
    #else
    static let metadataHeight = iOSMetadataHeight
    #endif
}

struct BackgroundPickerView: View {
    @Environment(\.appearanceTheme) private var theme
    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var preferences: AppearancePreferences {
        dependencies.appearancePreferences
    }

    private var columns: [GridItem] {
        #if os(tvOS)
        Array(
            repeating: GridItem(
                .flexible(),
                spacing: BackgroundPickerLayout.columnSpacing,
                alignment: .top
            ),
            count: BackgroundPickerLayout.tvOSColumnCount
        )
        #else
        [GridItem(.adaptive(
            minimum: horizontalSizeClass == .compact ? 155 : 280,
            maximum: 360
        ), spacing: 20, alignment: .top)]
        #endif
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                #if !os(iOS)
                Text(String(
                    localized: "appearance.backgroundPicker.title",
                    defaultValue: "Background"
                ))
                .font(.largeTitle.bold())
                #endif

                LazyVGrid(
                    columns: columns,
                    spacing: BackgroundPickerLayout.columnSpacing
                ) {
                    ForEach(BackgroundStyle.allCases) { style in
                        FocusableCard(
                            action: { preferences.backgroundStyle = style },
                            highlightsOnPress: true,
                            exposesButtonSemantics: true
                        ) { focused in
                            BackgroundStyleTile(
                                style: style,
                                controlColor: theme.palette.control.color,
                                selected: preferences.backgroundStyle == style,
                                focused: focused
                            )
                        }
                    }
                }
                #if os(tvOS)
                .frame(maxWidth: 1200)
                #endif
            }
            .screenContentInset()
        }
        #if os(iOS)
        .background(MobileSettingsAppearance.background.ignoresSafeArea())
        .tint(.primary)
        .mobileSettingsTitle("appearance.backgroundPicker.title")
        #endif
        .hidesNavigationBarChrome()
    }
}

private struct BackgroundStyleTile: View {
    let style: BackgroundStyle
    let controlColor: Color
    let selected: Bool
    let focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Group {
                #if os(tvOS)
                // Both backgrounds use black on Apple TV and share the same Search preview.
                Image("AppearancePreviewTelevision")
                    .resizable()
                #else
                AppBackgroundView(style: style)
                #endif
            }
            .aspectRatio(
                BackgroundPickerLayout.previewAspectRatio,
                contentMode: .fit
            )
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .accessibilityHidden(true)

            HStack(spacing: 10) {
                Text(style.title)
                    .font(.headline)
                    .lineLimit(2)
                    .minimumScaleFactor(0.78)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
            .frame(height: BackgroundPickerLayout.metadataHeight)
        }
        .padding(12)
        #if os(iOS)
        .mobileSettingsPanel()
        #else
        .background(
            RoundedRectangle(cornerRadius: 18)
                .fill(.white.opacity(focused ? 0.12 : 0.05))
        )
        #endif
        .overlay {
            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(selected ? selectionColor : .clear, lineWidth: 3)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
    private var selectionColor: Color {
        #if os(iOS)
        .primary
        #else
        controlColor
        #endif
    }

}
