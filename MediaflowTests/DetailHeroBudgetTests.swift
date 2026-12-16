import Testing
import SwiftUI
import UIKit
@testable import Mediaflow

/// Check the teaser against hosted SwiftUI font metrics at the wide hero's column width.
@MainActor
struct DetailHeroBudgetTests {
    private let textWidth: CGFloat = 760
    private let longSynopsis = String(
        repeating: "A football coach moves to London to manage a team in a league he knows nothing about. ",
        count: 8
    )

    @Test func aPendingSynopsisReservesWhatTheTextWillTake() {
        let pending = measured(DetailHeroSynopsis(text: nil, isPending: true, onTap: {}))
        let loaded = measured(DetailHeroSynopsis(text: longSynopsis, onTap: {}))
        #expect(abs(pending - loaded) < 1)
    }

    @Test func shortAndLongSynopsesUseTwoSubheadlineLines() {
        let reference = Text(longSynopsis)
            .font(.subheadline)
            .lineLimit(2, reservesSpace: true)
        let twoLines = measured(reference)
        let short = measured(DetailHeroSynopsis(text: "A short one.", onTap: {}))
        let long = measured(DetailHeroSynopsis(text: longSynopsis, onTap: {}))
        #expect(abs(short - twoLines) < 1)
        #expect(abs(long - twoLines) < 1)
    }

    @Test func aTitleWithoutSynopsisKeepsItsInformationButtonWithoutBlankLines() {
        let settled = measured(DetailHeroSynopsis(text: nil, onTap: {}))
        let loaded = measured(DetailHeroSynopsis(text: longSynopsis, onTap: {}))
        #expect(settled > 0)
        #expect(settled < loaded)
    }

    private func measured(_ view: some View) -> CGFloat {
        let host = UIHostingController(rootView: view.frame(width: textWidth))
        host.view.frame = CGRect(x: 0, y: 0, width: textWidth, height: 1080)
        host.view.layoutIfNeeded()
        return host.sizeThatFits(in: CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
    }
}
