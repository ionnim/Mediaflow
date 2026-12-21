import Testing
import SwiftUI
@testable import Mediaflow

/// The two strokes that mark focus (upstream #134). `MediaFocusRing` is drawn OUTSIDE the artwork it
/// marks, `focusStroke` on a panel's own edge, and the geometry rule that keeps the first concentric
/// is the thing five call sites got wrong while two got it right. It is pinned here because nothing
/// about a wrong radius fails to compile, and on screen it is a dark crescent in a corner that reads
/// as an artwork artifact rather than as a bug in the chrome.
struct FocusChromeTests {

    @Test("the ring derives a radius concentric with the content it marks")
    func ringIsConcentricWithItsContent() {
        // A rounded rectangle offset outward by d has radius r + d. The ring is padded out by its
        // own width, so a 12pt card needs a 16pt ring for the stroke's inner edge to land on the
        // card's corner. Reusing the content's radius is what pinched five sites.
        for contentRadius in [CGFloat(8), 10, 12, 14, 16, 20] {
            let ring = MediaFocusRing(cornerRadius: contentRadius, isFocused: true)
            #expect(ring.shape.cornerSize.width == contentRadius + MediaFocusRing<RoundedRectangle>.outset)
            #expect(ring.shape.cornerSize.height == contentRadius + MediaFocusRing<RoundedRectangle>.outset)
        }
    }

    @Test("the ring's outset is its stroke width, so the stroke exactly fills the gap")
    func outsetMatchesTheStrokeWidth() {
        // `strokeBorder` strokes inward from the path. The ring is padded out by `outset`, so a
        // stroke of the same width spans exactly that gap and its inner edge meets the content.
        // Changing one without the other leaves either a gap or a stroke lying on the artwork.
        #if os(tvOS)
        #expect(MediaFocusRing<RoundedRectangle>.outset == 2)
        #else
        #expect(MediaFocusRing<RoundedRectangle>.outset == 4)
        #endif
    }

    @Test("the on-panel stroke keeps its own width, and it is not the ring's")
    func panelStrokeIsThinnerThanTheRing() {
        #if os(tvOS)
        #expect(FocusStroke.width == 1.5)
        #else
        #expect(FocusStroke.width == 3)
        #endif
        // Deliberately different, and the reason is in the source: the ring owns the space it is
        // padded into, while a panel stroke sits on an edge whose padding the content is laid out
        // against. Asserted so the two are never "unified" as a drift.
        #expect(FocusStroke.width != MediaFocusRing<RoundedRectangle>.outset)
    }

    #if os(tvOS)
    @MainActor
    @Test("The top highlight is brighter than the symmetric edges and leaves artwork untouched in the centre")
    func raisedEdgeLighting() throws {
        for size in [CGSize(width: 400, height: 225), CGSize(width: 240, height: 360)] {
            let rendered = ImageRenderer(content: Color.black
                .frame(width: size.width, height: size.height)
                .overlay(MediaFocusRing(cornerRadius: 16, isFocused: true))
                .padding(4).background(.black))
            rendered.scale = 2
            let image = try #require(rendered.cgImage)
            let w = image.width, h = image.height
            var pixels = [UInt8](repeating: 0, count: w * h)
            let ctx = try #require(CGContext(data: &pixels, width: w, height: h,
                                            bitsPerComponent: 8, bytesPerRow: w,
                                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            func light(_ x: Int, _ y: Int) -> Int { Int(pixels[y * w + x]) }
            let left = light(9, h / 2)
            #expect(light(w / 2, 9) > left)
            #expect(abs(left - light(w - 10, h / 2)) <= 3)
            #expect(left > light(20, h / 2))
            #expect(light(20, h / 2) > 0)
            #expect(light(48, h / 2) == 0)
            #expect(light(w / 2, h / 2) == 0)
        }
    }
    #endif

    // MARK: artwork corners

    @Test("every artwork surface rounds at one radius")
    func artworkCorner() {
        #expect(ArtworkCorner.radius == 12)
    }

    /// Why there is one value and not two. The library tile and the Continue Watching still are the
    /// SAME surface size on every tier, since `tileSize` is `landscapeSize` scaled, and both sit on
    /// Home. They shipped at 16 and 12, which read as two roles and was one surface rounded two ways
    /// (upstream #134). If this identity ever breaks, a second radius may become arguable again, and
    /// this test is where that conversation starts.
    @Test("a library tile and a landscape still are the same surface")
    func tileAndLandscapeShareTheirSize() {
        for metrics in [LayoutMetrics.tv, .regular, .compact] {
            #expect(metrics.tileSize(cardScale: 1) == metrics.landscapeSize)
        }
    }
}
