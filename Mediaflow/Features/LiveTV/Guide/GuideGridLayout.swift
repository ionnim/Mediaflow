#if !os(macOS)
// The guide grid is a UICollectionView driven by the focus engine. macOS has neither, and the Mac draws the channel lineup instead (GuideView).
import UIKit

/// Program cells only. The channel column and the ruler are sibling views, so this layout owns no
/// pinned supplementaries and therefore never invalidates on scroll.
final class GuideGridLayout: UICollectionViewLayout {

    static let nowLineKind = "GuideNowLine"
    static let gridLineKind = "GuideGridLine"

    /// Geometry is supplied once per rebuild. Rows without guide data share the placeholder spans.
    var rowSpans: [[(x: CGFloat, width: CGFloat)]] = [] {
        didSet {
            // A batch update can query an item in a row that grew before the next prepare().
            cellAttributes.removeAll(keepingCapacity: true)
            cellsDirty = true
        }
    }

    var rowHeight: CGFloat = 100 { didSet { cellsDirty = true } }
    /// Axis span times points per minute.
    var totalWidth: CGFloat = 0
    var nowX: CGFloat = 0
    /// Content-space x of every half-hour line, matching the ruler's chip edges.
    var gridlineXs: [CGFloat] = [] { didSet { cellsDirty = true } }

    private var cellAttributes: [Int: [UICollectionViewLayoutAttributes]] = [:]
    private var gridlineAttributes: [UICollectionViewLayoutAttributes] = []
    private var contentHeight: CGFloat = 0
    /// Updating the now line must not rebuild any channel rows.
    private var cellsDirty = true

    /// A bare `invalidateLayout()` does not reliably arrive with `invalidateEverything` set, so it
    /// marks the cells itself.
    override func invalidateLayout() {
        cellsDirty = true
        super.invalidateLayout()
    }

    override func invalidateLayout(with context: UICollectionViewLayoutInvalidationContext) {
        if context.invalidateEverything || context.invalidateDataSourceCounts {
            cellsDirty = true
        }
        super.invalidateLayout(with: context)
    }

    override func prepare() {
        super.prepare()
        guard cellsDirty else { return }
        cellsDirty = false
        contentHeight = CGFloat(rowSpans.count) * rowHeight
        cellAttributes.removeAll(keepingCapacity: true)
        // Gridlines span the full content height at zIndex -1 so programs and the now line draw on top.
        gridlineAttributes = gridlineXs.enumerated().map { index, x in
            let attributes = UICollectionViewLayoutAttributes(
                forDecorationViewOfKind: Self.gridLineKind, with: IndexPath(item: index, section: 0))
            attributes.frame = CGRect(x: x, y: 0, width: 1, height: contentHeight)
            attributes.zIndex = -1
            return attributes
        }
    }

    override var collectionViewContentSize: CGSize {
        CGSize(width: max(totalWidth, 1), height: contentHeight)
    }

    /// A large playlist can have nearly a million hourly placeholders. Materialize only the rows
    /// UIKit asks for, keeping nearby rows for focus moves and horizontal scrolling.
    private func attributes(for section: Int) -> [UICollectionViewLayoutAttributes] {
        if let cached = cellAttributes[section] { return cached }
        let y = CGFloat(section) * rowHeight
        let cells = rowSpans[section].enumerated().map { item, span in
            let attributes = UICollectionViewLayoutAttributes(
                forCellWith: IndexPath(item: item, section: section))
            attributes.frame = CGRect(x: span.x, y: y, width: max(span.width, 1), height: rowHeight)
            return attributes
        }
        if cellAttributes.count >= 128 {
            cellAttributes = cellAttributes.filter { abs($0.key - section) < 32 }
        }
        cellAttributes[section] = cells
        return cells
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard rowSpans.indices.contains(indexPath.section),
              rowSpans[indexPath.section].indices.contains(indexPath.item) else { return nil }
        return attributes(for: indexPath.section)[indexPath.item]
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        let sectionCount = rowSpans.count
        guard sectionCount > 0, rowHeight > 0 else { return [] }
        var result = gridlineAttributes.filter { $0.frame.intersects(rect) }
        let firstRow = max(0, Int(rect.minY / rowHeight))
        let lastRow = min(sectionCount - 1, Int(rect.maxY / rowHeight))
        if firstRow <= lastRow {
            for section in firstRow...lastRow {
                result.append(contentsOf: attributes(for: section).filter { $0.frame.intersects(rect) })
            }
        }
        if let now = nowLineAttributes(), now.frame.intersects(rect) { result.append(now) }
        return result
    }

    override func layoutAttributesForDecorationView(
        ofKind elementKind: String, at indexPath: IndexPath
    ) -> UICollectionViewLayoutAttributes? {
        switch elementKind {
        case Self.nowLineKind:
            nowLineAttributes()
        case Self.gridLineKind:
            indexPath.item < gridlineAttributes.count ? gridlineAttributes[indexPath.item] : nil
        default:
            nil
        }
    }

    private func nowLineAttributes() -> UICollectionViewLayoutAttributes? {
        guard contentHeight > 0, nowX >= 0, nowX <= totalWidth else { return nil }
        let attributes = UICollectionViewLayoutAttributes(
            forDecorationViewOfKind: Self.nowLineKind, with: IndexPath(item: 0, section: 0))
        attributes.frame = CGRect(x: nowX - 1, y: 0, width: 2, height: contentHeight)
        attributes.zIndex = 3
        return attributes
    }
}
#endif
