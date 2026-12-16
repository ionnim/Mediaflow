import SwiftUI

/// upstream #140. One row of the sidebar has three looks. Focus wins over selection, because a
/// viewer moving through the rail needs to see where they are before they see where they were.
///
enum SidebarItemState: Equatable {
    case rest
    case selected
    case focused

    static func resolve(isFocused: Bool, isSelected: Bool) -> SidebarItemState {
        if isFocused { return .focused }
        return isSelected ? .selected : .rest
    }

    var fill: Color {
        switch self {
        case .rest: .clear
        case .selected: .primary.opacity(0.12)
        case .focused: .white
        }
    }

    /// The focus pill stays bright over artwork and uses a dark foreground.
    var labelColor: Color {
        self == .focused ? .black : .primary
    }
}
