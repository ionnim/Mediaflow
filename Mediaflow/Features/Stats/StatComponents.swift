import SwiftUI

/// A labelled number tile in the stats count grid; focusable so the non-focusable header above the grid is reachable (scrollable into view) on tvOS.
struct StatTile: View {
    let icon: String
    let value: String
    let label: LocalizedStringKey
    let tint: StatisticsTint

    @Environment(\.horizontalSizeClass) private var hSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.title)
                .foregroundStyle(tint.color(in: colorScheme))
            Text(value)
                .font(.system(size: hSizeClass == .compact ? 26 : 40, weight: .bold, design: .rounded))
                .monospacedDigit()
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, hSizeClass == .compact ? 16 : 28)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(focused ? Color.Theme.focusFill : Color.white.opacity(0.05))
        )
        .focusStroke(cornerRadius: 16, isFocused: focused)
        .focusResponse(.tile.flat, isFocused: focused)
        #if os(tvOS)
        .focusableSurface(true)
        .focused($focused)
        #endif
    }
}
