import SwiftUI

enum AccentPickerLayout {
    static let tvOSColumnCount = 4

    #if os(tvOS)
    static let columnSpacing: CGFloat = 24
    static let swatchSize: CGFloat = 80
    static let contentSpacing: CGFloat = 12
    /// Two lines of tvOS headline (38pt) plus leading. Long names in Ukrainian,
    /// Finnish and Polish need the second line, so the row reserves it even
    /// though most names fit on one. Both rows centre their content, otherwise
    /// the reserve reads as a hole under the name.
    static let titleHeight: CGFloat = 96
    /// One line of tvOS caption (25pt).
    static let statusHeight: CGFloat = 32
    #else
    static let columnSpacing: CGFloat = 18
    static let swatchSize: CGFloat = 64
    static let contentSpacing: CGFloat = 10
    static let titleHeight: CGFloat = 46
    static let statusHeight: CGFloat = 20
    #endif
}

struct AccentColorPickerView: View {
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
                spacing: AccentPickerLayout.columnSpacing,
                alignment: .top
            ),
            count: AccentPickerLayout.tvOSColumnCount
        )
        #else
        [GridItem(
            .adaptive(
                minimum: horizontalSizeClass == .compact ? 130 : 190,
                maximum: 260
            ),
            spacing: AccentPickerLayout.columnSpacing,
            alignment: .top
        )]
        #endif
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                Text(String(
                    localized: "appearance.accentPicker.title",
                    defaultValue: "Accent Color"
                ))
                .font(.largeTitle.bold())

                LazyVGrid(
                    columns: columns,
                    spacing: AccentPickerLayout.columnSpacing
                ) {
                    ForEach(AccentPreset.allCases) { preset in
                        FocusableCard(
                            action: { preferences.accentChoice = preset },
                            exposesButtonSemantics: true
                        ) { focused in
                            AccentPresetTile(
                                preset: preset,
                                selected: preferences.accentChoice == preset,
                                focused: focused
                            )
                        }
                    }
                }
            }
            .screenContentInset()
        }
        .hidesNavigationBarChrome()
    }
}

private struct AccentPresetTile: View {
    let preset: AccentPreset
    let selected: Bool
    let focused: Bool

    var body: some View {
        VStack(spacing: AccentPickerLayout.contentSpacing) {
            Circle()
                .fill(preset.palette.control.color)
                .frame(
                    width: AccentPickerLayout.swatchSize,
                    height: AccentPickerLayout.swatchSize
                )
                .overlay(Circle().stroke(Color.Theme.hairline, lineWidth: 1))
            Text(preset.title)
                .font(.headline)
                .lineLimit(2)
                .minimumScaleFactor(0.6)
                .multilineTextAlignment(.center)
                .frame(height: AccentPickerLayout.titleHeight)
            HStack(spacing: 6) {
                if selected {
                    Image(systemName: "checkmark")
                    Text(selectedLabel)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(height: AccentPickerLayout.statusHeight)
        }
        .padding(18)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 18)
                .fill(focused ? Color.Theme.focusFill : Color.white.opacity(0.05))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(
                    selected ? preset.palette.control.color : .clear,
                    lineWidth: 3
                )
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(Text(selected ? selectedLabel : ""))
    }

    private var selectedLabel: String {
        String(localized: "appearance.selected", defaultValue: "Selected")
    }
}
