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

    @Test("Episode focus uses the platform artwork edge")
    func focusRing() {
        #expect(EpisodeCardStroke.role(isFocused: true) == .focused)
        #expect(EpisodeCardStroke.focused.lineWidth == MediaFocusRing<RoundedRectangle>.outset)
    }

    @Test("The focus ring fits in the reserved margin")
    func ringFits() {
        #expect(EpisodeCardStroke.ringMargin >= EpisodeCardStroke.focused.lineWidth)
    }

    #if os(tvOS)
    @MainActor
    @Test("Both episode sizes leave a gap between the raised still, caption and next column")
    func televisionEpisodeSpacing() {
        for scale in [CGFloat(1), AppearancePreferences.largeCardScale] {
            let size = TVEpisodeLayout.size(scale: scale)
            let zoom = TVEpisodeLayout.still.scale
            let edge = EpisodeCardStroke.ringMargin * zoom
            let horizontal = size.width * (zoom - 1) / 2 + edge
            let vertical = size.height * (zoom - 1) / 2 + edge
            #expect(size.width * 9 == size.height * 16)
            #expect(horizontal < TVEpisodeLayout.spacing)
            #expect(vertical < TVEpisodeLayout.rowPadding)
            #expect(vertical < TVEpisodeLayout.textGap)
            #expect(TVEpisodeLayout.captionHeight * (TVEpisodeLayout.captionScale - 1) < TVEpisodeLayout.rowPadding)
            #expect(SeerrEpisodeCard.size(compact: false, cardScale: scale) == size)
        }
    }
    #endif
}
