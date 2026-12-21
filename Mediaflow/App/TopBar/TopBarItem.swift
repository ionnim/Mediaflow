#if os(tvOS)
import SwiftUI

/// Where focus can sit inside the top bar. The content's own focus stays the content's business.
enum TopBarFocus: Hashable {
    case item(ShellTab)
    case profile
    case catalogSearch
}

/// The main destinations use the iPad's text tabs. The compact bar keeps icons when there are
/// more destinations, and reveals the name of the selected one.
struct TopBarItem: View {
    let tab: ShellTab
    let isSelected: Bool
    let showsTitle: Bool
    /// The bar holds focus, so the active item is the white focus pill rather than the resting one.
    let barIsFocused: Bool
    @FocusState.Binding var focus: TopBarFocus?
    let onClick: () -> Void

    @Environment(\.appState) private var appState

    /// Measured width of the full title, so the visible copy can animate from zero to it.
    @State private var labelWidth: CGFloat = 0
    @State private var focusAcquiredAt: Date?

    private var isFocused: Bool { focus == .item(tab) }

    private var state: SidebarItemState {
        .resolve(isFocused: isFocused, isSelected: isSelected)
    }

    var body: some View {
        // A move command and a long-press gesture compete for Select on tvOS.
        // Keep the drift guard, but let the system deliver the button action.
        Button {
            guard isFocused, let focusAcquiredAt,
                  Date().timeIntervalSince(focusAcquiredAt) >= StableTapModifier.stableFocusWindow else { return }
            onClick()
        } label: { tabLabel }
        .buttonStyle(TopBarItemStyle())
        .disabled(!barIsFocused && !isSelected)
        .focused($focus, equals: .item(tab))
        .onChange(of: isFocused, initial: true) { _, value in
            focusAcquiredAt = value ? Date() : nil
        }
        .accessibilityLabel(accessibilityTitle)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(tab.accessibilityIdentifier)
    }

    private struct TopBarItemStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View { configuration.label }
    }

    private var tabLabel: some View {
        HStack(spacing: 0) {
            if showsTitle {
                title
            } else {
                icon
                title
                    .frame(width: isSelected ? (labelWidth > 0 ? labelWidth : nil) : 0, alignment: .leading)
                    .opacity(isSelected ? 1 : 0)
                    .clipped()
            }
        }
        .padding(.horizontal, TopBarMetrics.itemHorizontalPadding)
        .frame(height: TopBarMetrics.itemHeight)
        .fixedSize(horizontal: true, vertical: false)
        // A hidden full-size copy measures the title even while the visible one is closed.
        .background(alignment: .leading) {
            if !showsTitle {
                title
                    .hidden()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { labelWidth = $0 }
            }
        }
        // Always present and only recoloured: one pill handed between items by matched geometry
        // jumped to the new item a frame early and dragged the title's position with it (measured).
        .background(Capsule().fill(state.fill))
        .contentShape(Capsule())
    }

    @ViewBuilder
    private var icon: some View {
        if tab == .profiles, let user = appState.activeUser {
            SidebarProfileAvatar(user: user, state: state)
                .frame(width: TopBarMetrics.avatarDiameter, height: TopBarMetrics.avatarDiameter)
        } else {
            // .monochrome: "tv" renders hierarchically and would otherwise ignore the colour.
            Image(systemName: tab.systemImage)
                .symbolRenderingMode(.monochrome)
                .font(.callout.weight(.semibold))
                .foregroundStyle(state.labelColor)
        }
    }

    /// Both colours stand in place and only cross-fade. Recolouring one copy as focus arrived rebuilt
    /// the text, and a rebuilt text lands at its END position at once while the item is still moving
    /// there, so the title slid in from under the icon (measured with a slowed animation).
    private var title: some View {
        ZStack(alignment: .leading) {
            titleText
                .foregroundStyle(SidebarItemState.selected.labelColor)
                .opacity(state == .focused ? 0 : 1)
            titleText
                .foregroundStyle(SidebarItemState.focused.labelColor)
                .opacity(state == .focused ? 1 : 0)
        }
        .font(.callout.weight(.semibold))
        .lineLimit(1)
        .minimumScaleFactor(0.82)
        .frame(maxWidth: 200)
        .padding(.leading, showsTitle ? 0 : TopBarMetrics.labelSpacing)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var titleText: Text {
        if tab == .profiles, let user = appState.activeUser {
            Text(verbatim: user.name)
        } else {
            tab.title
        }
    }

    private var accessibilityTitle: Text {
        titleText
    }
}
#endif
