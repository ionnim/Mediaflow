#if !os(macOS)
import Testing
import UIKit
@testable import Mediaflow

@Suite("Guide grid layout")
@MainActor
struct GuideGridLayoutTests {

    private func makeLayout() -> GuideGridLayout {
        let layout = GuideGridLayout()
        layout.rowHeight = 100
        layout.totalWidth = 1000
        layout.rowSpans = [[(x: 0, width: 200), (x: 200, width: 300)], [(x: 0, width: 500)]]
        _ = UICollectionView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), collectionViewLayout: layout)
        layout.prepare()
        return layout
    }

    @Test("a now-line invalidation keeps the cells it already built")
    func nowLineKeepsCells() throws {
        let layout = makeLayout()
        let before = try #require(layout.layoutAttributesForItem(at: IndexPath(item: 1, section: 0)))
        layout.nowX = 375
        let context = UICollectionViewLayoutInvalidationContext()
        context.invalidateDecorationElements(
            ofKind: GuideGridLayout.nowLineKind, at: [IndexPath(item: 0, section: 0)])
        layout.invalidateLayout(with: context)
        layout.prepare()
        let after = try #require(layout.layoutAttributesForItem(at: IndexPath(item: 1, section: 0)))
        #expect(before === after)
        let line = try #require(layout.layoutAttributesForDecorationView(
            ofKind: GuideGridLayout.nowLineKind, at: IndexPath(item: 0, section: 0)))
        #expect(line.frame.midX == 375)
    }

    @Test("the viewport at the end of a large lineup contains only the visible rows")
    func lastRows() throws {
        let layout = makeLayout()
        layout.rowSpans = Array(repeating: [(x: 0, width: 500)], count: 20_000)
        layout.prepare()
        #expect(layout.collectionViewContentSize.height == 2_000_000)
        let rect = CGRect(x: 125, y: 1_999_800, width: 250, height: 200)
        let visible = try #require(layout.layoutAttributesForElements(in: rect))
        #expect(visible.map(\.indexPath.section) == [19_998, 19_999])
    }

    @Test("new spans rebuild the cells")
    func newSpansRebuild() throws {
        let layout = makeLayout()
        layout.rowSpans = [[(x: 50, width: 100)]]
        layout.prepare()
        let cell = try #require(layout.layoutAttributesForItem(at: IndexPath(item: 0, section: 0)))
        #expect(cell.frame == CGRect(x: 50, y: 0, width: 100, height: 100))
        #expect(layout.layoutAttributesForItem(at: IndexPath(item: 0, section: 1)) == nil)
    }

    @Test("a full invalidation rebuilds the cells")
    func fullInvalidationRebuilds() throws {
        let layout = makeLayout()
        let before = try #require(layout.layoutAttributesForItem(at: IndexPath(item: 0, section: 1)))
        layout.invalidateLayout()
        layout.prepare()
        let after = try #require(layout.layoutAttributesForItem(at: IndexPath(item: 0, section: 1)))
        #expect(before !== after)
        #expect(after.frame == CGRect(x: 0, y: 100, width: 500, height: 100))
    }
}
#endif
