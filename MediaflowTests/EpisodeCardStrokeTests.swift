import Foundation
import SwiftUI
import Testing
@testable import Mediaflow

struct EpisodeCardStrokeTests {
    @Test("An unfocused episode draws no ring")
    func plainCard() {
        #expect(EpisodeCardStroke.role(isFocused: false) == .none)
        #expect(EpisodeCardStroke.none.lineWidth == 0)
    }

    @Test("Focus draws the four-point ring")
    func focusRing() {
        #expect(EpisodeCardStroke.role(isFocused: true) == .focused)
        #expect(EpisodeCardStroke.focused.lineWidth == MediaFocusRing<RoundedRectangle>.outset)
    }

    @Test("The focus ring fits in the reserved margin")
    func ringFits() {
        #expect(EpisodeCardStroke.ringMargin >= EpisodeCardStroke.focused.lineWidth)
    }
}
