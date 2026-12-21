import SwiftUI

#if os(tvOS)
import UIKit

/// The tvOS navigation shell when the viewer keeps the top bar: the bar Mediaflow draws itself, over
/// the selected tab's content. It does what the system `TabView` did, measured against it in the
/// tvOS 26 simulator, and only the bar's look changes:
///
/// - focus on a tab selects it, and an up-press from the content lands on the selected tab;
/// - the bar rides up with the page's scroll, one point per point, and comes back with it;
/// - a tab's page is built the first time it is selected and kept from then on, so walking the bar
///   does not rebuild what it passes, and a page keeps its scroll and its stack;
/// - Menu leaves the content for the bar, then the bar for Home, then the app (`SidebarExitPolicy`).
struct TopBarShell<Content: View>: View {
    let tabs: [ShellTab]
    @Binding var selectedTab: ShellTab
    let isProfileOverlayPresented: Bool
    let onOpenCatalogSearch: () -> Void
    @ViewBuilder let content: (ShellTab) -> Content

    @FocusState private var focus: TopBarFocus?
    @Environment(\.appState) private var appState
    @Environment(\.resetFocus) private var resetFocus
    /// Mirrors the focus, so the Menu policy and the bar's offset can ask where it is without reading
    /// `@FocusState` mid-update.
    @State private var barFocus: TopBarFocus?
    @Namespace private var shellFocus
    /// Tabs whose page exists. A page is built on its first visit, the way `TabView` built it.
    @State private var builtTabs: Set<ShellTab> = []
    /// Per tab, because each page asks for itself: a detail left open in one tab must not hide the
    /// bar over another.
    @State private var chromeHidden: [ShellTab: Bool] = [:]
    @State private var pendingBarFocus: ShellTab?
    /// Not `@State` values: a scroll writes here every frame, and only the bar may redraw for it.
    @State private var ride = ShellBarRide()
    /// Bumped per tab when Menu brings the viewer up to the bar, which the page answers by
    /// scrolling to its top (see `drivesShellBar`).
    @State private var scrollToTopRequests: [ShellTab: Int] = [:]
    /// Select and Down share the same first control, regardless of the tab's horizontal position.
    @State private var pageFocusRequests: [ShellTab: Int] = [:]
    /// The page on screen. It trails `selectedTab` by one update so the switch can run in an
    /// animation that knows its direction, including the first visit that builds the page.
    @State private var shownTab: ShellTab?
    /// Where the arriving page comes from, see `ShellPageSwitch`.
    @State private var switchDirection: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var selectedHidesChrome: Bool { chromeHidden[selectedTab] ?? false }
    private var focusIsInBar: Bool { barFocus != nil }
    private var showsProfileButton: Bool { headingToProfile != nil }

    private var headingToProfile: UIFocusHeading? {
        guard appState.activeUser != nil else { return nil }
        switch selectedTab {
        case .home: return .left
        case .catalog: return .up
        case .settings: return .right
        default: return nil
        }
    }

    private var exitOutcome: SidebarExitPolicy.Outcome {
        // Back from the profile shortcut returns to the selected tab, as it does from the page.
        let isTabFocused = if case .item = barFocus { true } else { false }
        return SidebarExitPolicy.next(focusIsInRail: isTabFocused, selectedTab: selectedTab)
    }

    var body: some View {
        ZStack(alignment: .top) {
            ForEach(tabs.filter { builtTabs.contains($0) }, id: \.self) { tab in
                page(for: tab)
            }
        }
        .focusSectionCompat()
        .overlay(alignment: .top) {
            RidingBar(ride: ride, tab: selectedTab, isDown: focusIsInBar, isHidden: selectedHidesChrome) {
                bar
            }
                .padding(.top, TopBarMetrics.barTop)
                .opacity(selectedHidesChrome ? 0 : 1)
                .disabled(selectedHidesChrome)
                .accessibilityHidden(selectedHidesChrome)
                .animation(.easeInOut(duration: SidebarMetrics.expandDuration), value: selectedHidesChrome)
                .animation(.easeInOut(duration: SidebarMetrics.expandDuration), value: focusIsInBar)
                .ignoresSafeArea(edges: .top)
        }
        .onAppear {
            builtTabs.insert(selectedTab)
            shownTab = selectedTab
        }
        .onChange(of: selectedTab) { old, tab in
            pendingBarFocus = nil
            switchDirection = ShellPageSwitch.direction(from: old, to: tab, in: tabs)
            withAnimation(ShellPageSwitch.fadeIn) {
                builtTabs.insert(tab)
                shownTab = tab
            }
        }
        .onChange(of: tabs) { _, now in
            builtTabs.formIntersection(now)
        }
        .onChange(of: selectedHidesChrome) { _, hidesChrome in
            if !hidesChrome, let tab = pendingBarFocus {
                focusBar(for: tab)
            }
        }
        .onChange(of: focus) { previousFocus, newValue in
            // The picker tab can sit between Settings and the avatar when several profiles are saved.
            // Keep Settings selected while a right move from there lands on the avatar.
            if previousFocus == .item(.settings), newValue == .item(.profiles), selectedTab == .settings,
               !selectedHidesChrome, showsProfileButton {
                focus = .profile
                return
            }
            barFocus = newValue
            // Focus selects, as it did in the system bar.
            if case .item(let tab) = newValue, tab != selectedTab {
                selectedTab = tab
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.movementDidFailNotification)) { notification in
            guard !selectedHidesChrome, !isProfileOverlayPresented, let focusedControl = focus,
                  focusedControl == barFocus,
                  let context = notification.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext
            else { return }
            if focusedControl == .profile && context.focusHeading.contains(.right) {
                focus = .item(.home)
            } else if focusedControl == .item(selectedTab), let headingToProfile,
                      context.focusHeading.contains(headingToProfile) {
                focus = .profile
            }
        }
        // Menu is ours only while the bar is on screen and there is a step left in the chain; on the
        // last step the system's own handling has to see the press (see SidebarShell).
        .onExitCommandIfEnabled(!selectedHidesChrome && exitOutcome != .leaveApp) {
            switch exitOutcome {
            case .focusRail:
                focusBar(for: selectedTab)
            case .selectHome:
                selectedTab = .home
                focus = .item(.home)
            case .leaveApp:
                break
            }
        }
        .focusScope(shellFocus)
    }

    private func page(for tab: ShellTab) -> some View {
        let isSelected = tab == selectedTab
        let isShown = tab == shownTab
        return content(tab)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // The room the bar takes, which the page's ROOT claims (see `reservesShellBar`).
            .environment(\.shellBarInset, TopBarMetrics.contentInset)
            .environment(\.shellProvidesProfileButton, true)
            .environment(\.shellBarScroll, ShellBarScroll(ride: ride, tab: tab))
            .environment(\.shellBarScrollToTop, scrollToTopRequests[tab] ?? 0)
            .environment(\.focusShellTab, ViewAction(owner: tab) { focusBar(for: tab) })
            .environment(\.shellPageFocusRequest, pageFocusRequests[tab] ?? 0)
            .environment(\.shellPageIsShown, isShown)
            .onPreferenceChange(ShellChromeHiddenKey.self) { hidden in
                chromeHidden[tab] = hidden
            }
            // A kept page stays mounted but leaves the screen and the focus engine. It fades out
            // towards the side it lies on, and the arriving one fades in from the other.
            .opacity(isShown ? 1 : 0)
            .offset(x: slideDistance * ShellPageSwitch.restingSide(of: tab, shown: shownTab, in: tabs))
            .transition(
                AnyTransition.opacity.combined(with: .offset(x: slideDistance * switchDirection))
                    .animation(ShellPageSwitch.fadeIn)
            )
            .animation(ShellPageSwitch.animation(isShown: isShown), value: isShown)
            .allowsHitTesting(isSelected)
            .disabled(!isSelected)
            .accessibilityHidden(!isSelected)
            // The shell opens on the content, as it did under the system bar.
            .prefersDefaultFocus(isSelected, in: shellFocus)
    }

    private func focusBar(for tab: ShellTab) {
        guard tab == selectedTab else { return }
        if selectedHidesChrome {
            pendingBarFocus = tab
            return
        }
        pendingBarFocus = nil
        scrollToTopRequests[tab, default: 0] += 1
        focus = .item(tab)
    }

    private var slideDistance: CGFloat {
        reduceMotion ? 0 : TopBarMetrics.pageSlide
    }

    private var bar: some View {
        ZStack(alignment: .trailing) {
            tabStrip
                .accessibilityElement(children: .contain)
                .frame(maxWidth: .infinity)

            HStack(spacing: 10) {
                if selectedTab == .catalog, appState.isSeerrConnected {
                    CatalogSearchButton(action: onOpenCatalogSearch)
                        .focused($focus, equals: .catalogSearch)
                }
                if showsProfileButton {
                    TVProfileButton(topBarFocus: $focus)
                        .onMoveCommand { direction in
                            if direction == .right, !isProfileOverlayPresented { focus = .item(.home) }
                        }
                }
            }
            .padding(.trailing, 24)
        }
        // The entire row forms a focus section, including the space to either side of the tabs.
        .focusSectionCompat()
    }

    private var tabStrip: some View {
        HStack(spacing: TopBarMetrics.itemSpacing) {
            ForEach(tabs, id: \.self) { tab in
                TopBarItem(
                    tab: tab,
                    isSelected: tab == selectedTab,
                    showsTitle: tabs.count <= 8 && [.home, .mediaLibrary, .catalog, .liveTV, .search].contains(tab),
                    barIsFocused: focusIsInBar,
                    focus: $focus,
                    onClick: { enterPage(tab, resetDefaultFocus: true) }
                )
                .onMoveCommand { direction in
                    if direction == .down { enterPage(tab, resetDefaultFocus: false) }
                    if tab == selectedTab, showsProfileButton, !isProfileOverlayPresented,
                       (direction == .left && tab == .home || direction == .right && tab == .settings) {
                        focus = .profile
                    }
                }
            }
        }
        .padding(TopBarMetrics.panelPadding)
        .glassEffect(.regular, in: Capsule())
        // One curve for everything the bar does, keyed on the focus too: the pill follows focus,
        // and keyed on the selection alone it jumped to the new tab a frame before the titles moved.
        .animation(.smooth(duration: 0.32), value: focus)
        .animation(.smooth(duration: 0.32), value: selectedTab)
        .animation(.smooth(duration: 0.32), value: focusIsInBar)
    }

    private func enterPage(_ tab: ShellTab, resetDefaultFocus: Bool) {
        guard tab == selectedTab, !selectedHidesChrome, !isProfileOverlayPresented else { return }
        // Select doesn't move the focus engine down like the directional
        // press does. Release the tab before UIKit requests its keyboard.
        if tab == .search && resetDefaultFocus { focus = nil }
        // Avoid competing with the page's explicit focus target on the same update.
        if resetDefaultFocus && (tab == .profiles || tab == .downloads || tab == .music) {
            resetFocus(in: shellFocus)
        }
        pageFocusRequests[tab, default: 0] += 1
    }
}

/// The bar's ride, split from the shell so the page's scroll redraws the bar and nothing else. Read
/// in the shell's body, every scroll frame rebuilt the shell and with it every kept page.
private struct RidingBar<Bar: View>: View {
    let ride: ShellBarRide
    let tab: ShellTab
    /// A focused bar is always fully down: Menu from a scrolled page brings the viewer to it, and it
    /// has to be there to be seen.
    let isDown: Bool
    let isHidden: Bool
    @ViewBuilder let bar: Bar

    var body: some View {
        bar.offset(y: isHidden ? -TopBarMetrics.travel : (isDown ? 0 : -ride.lift(for: tab)))
    }
}
#endif

/// How far each tab's root scroll has carried the top bar up, clamped to the bar's travel. Only a
/// change inside that range is stored, so scrolling deeper than the bar can go costs nothing.
@MainActor @Observable
final class ShellBarRide {
    private var lifts: [ShellTab: CGFloat] = [:]

    func lift(for tab: ShellTab) -> CGFloat {
        lifts[tab] ?? 0
    }

    func report(_ offset: CGFloat, for tab: ShellTab) {
        let lift = min(max(offset, 0), TopBarMetrics.travel)
        if lifts[tab] != lift {
            lifts[tab] = lift
        }
    }
}

/// Hands a tab's root scroll offset to the top bar, which rides up with it. Equatable by identity,
/// so the environment value stays the same across the shell's updates and no page redraws for it.
struct ShellBarScroll: Equatable {
    let ride: ShellBarRide
    let tab: ShellTab

    @MainActor
    func report(_ offset: CGFloat) {
        ride.report(offset, for: tab)
    }

    static func == (lhs: ShellBarScroll, rhs: ShellBarScroll) -> Bool {
        lhs.ride === rhs.ride && lhs.tab == rhs.tab
    }
}

extension EnvironmentValues {
    @Entry var shellBarScroll: ShellBarScroll?
    /// Changes when the top bar asks the page under it to scroll back to its top.
    @Entry var shellBarScrollToTop = 0
    /// Changes when Select or Down hands focus to the page. The shell's focus reset only
    /// reaches SwiftUI views, so a page whose first stop is UIKit (the search keyboard) takes it here.
    @Entry var shellPageFocusRequest = 0
    /// The room the top bar takes above a tab's root page, zero everywhere else. Claimed once, by
    /// the page's root, and zeroed for everything inside it, so a pushed screen, a sheet or a cover
    /// never inherits it.
    @Entry var shellBarInset: CGFloat = 0
    #if os(tvOS)
    /// The top bar hosts the profile button for its pages. Sidebar pages keep their header button.
    @Entry var shellProvidesProfileButton = false
    /// Lets controls beyond the tab strip's horizontal bounds move focus up to the selected tab.
    @Entry var focusShellTab: ViewAction<ShellTab>?
    #endif
    /// False while a kept tab page sits hidden behind the one on screen. Kept pages stay mounted,
    /// so anything that animates on a clock (the Home banner's dwell line) has to stop by itself:
    /// it otherwise drew every frame under the other tabs, about 7% of the main thread while idle
    /// on Settings in a tvOS simulator trace.
    @Entry var shellPageIsShown = true
}

extension View {
    /// Claims the top bar's room for a tab root that has no navigation stack of its own.
    /// `ThemeNavigationStack` does this for every root that has one: a safe-area inset applied
    /// OUTSIDE a navigation stack never reaches its root on tvOS, where the stack is UIKit (measured
    /// in the tvOS 26 simulator, the root page started at the top as if nothing were there).
    func reservesShellBar() -> some View {
        modifier(ReservesShellBar())
    }

    /// The inset itself, for a caller that read `shellBarInset` outside the content it pads.
    @ViewBuilder
    func shellBarInset(_ inset: CGFloat) -> some View {
        if inset > 0 {
            safeAreaInset(edge: .top, spacing: 0) {
                Color.clear.frame(height: inset)
            }
        } else {
            self
        }
    }

    /// Marks the scroll view the top bar rides with: a tab's ROOT page, the one under the bar. The
    /// system bar picked that scroll view by itself; a hand-drawn bar has to be told. A page that does
    /// not say keeps the bar in place, which costs nothing but the ride. It is also the scroll view
    /// Menu sends back to the top.
    func drivesShellBar(position: Binding<ScrollPosition>? = nil) -> some View {
        modifier(DrivesShellBar(pagePosition: position))
    }
}

private struct ReservesShellBar: ViewModifier {
    @Environment(\.shellBarInset) private var inset

    func body(content: Content) -> some View {
        content
            .environment(\.shellBarInset, 0)
            .shellBarInset(inset)
    }
}

private struct DrivesShellBar: ViewModifier {
    let pagePosition: Binding<ScrollPosition>?
    @Environment(\.shellBarScroll) private var shellBarScroll
    @Environment(\.shellBarScrollToTop) private var scrollToTop
    @State private var position = ScrollPosition(edge: .top)

    func body(content: Content) -> some View {
        #if os(tvOS)
        content
            .scrollPosition(pagePosition ?? $position)
            // Clamped here as well, so the action stops firing once the bar is fully up.
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                min(max(geometry.contentOffset.y + geometry.contentInsets.top, 0), TopBarMetrics.travel)
            } action: { _, offset in
                shellBarScroll?.report(offset)
            }
            .onChange(of: scrollToTop) {
                withAnimation(.easeOut(duration: 0.25)) {
                    (pagePosition ?? $position).wrappedValue.scrollTo(edge: .top)
                }
            }
        #else
        content
        #endif
    }
}
