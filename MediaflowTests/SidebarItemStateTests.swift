import Testing
import SwiftUI
@testable import Mediaflow

/// Navigation uses the same neutral glyphs over Liquid Glass in both color schemes.
struct SidebarItemStateTests {

    @Test("focus beats selection, including on the selected row")
    func focusWins() {
        #expect(SidebarItemState.resolve(isFocused: true, isSelected: true) == .focused)
        #expect(SidebarItemState.resolve(isFocused: true, isSelected: false) == .focused)
        #expect(SidebarItemState.resolve(isFocused: false, isSelected: true) == .selected)
        #expect(SidebarItemState.resolve(isFocused: false, isSelected: false) == .rest)
    }

    @Test("the focused row uses dark glyphs on a bright pill")
    func focusedRowInverts() {
        #expect(SidebarItemState.focused.fill == .white)
        #expect(SidebarItemState.focused.labelColor == .black)
    }

    @Test("resting and selected rows use a system foreground")
    func restAndSelectedUseSystemForeground() {
        #expect(SidebarItemState.rest.labelColor == .primary)
        #expect(SidebarItemState.selected.labelColor == .primary)
        #expect(SidebarItemState.selected.fill == .primary.opacity(0.12))
        #expect(SidebarItemState.rest.fill == Color.clear)
    }
}
