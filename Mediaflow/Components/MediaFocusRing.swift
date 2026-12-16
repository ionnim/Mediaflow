import SwiftUI

/// The ring half of the focus gesture. Its settle time is `FocusResponse.card`'s and not a literal:
/// the ring eased over 0.2 while every cast portrait and every Seerr episode still lifted over 0.15,
/// so the two halves of one gesture arrived at different times on the same element (upstream #130).
///
/// Prefer ``init(cornerRadius:isFocused:)``. The ring is drawn `outset` points OUTSIDE the content
/// it marks, and a rounded rectangle offset outward by d has radius `r + d`, so a ring that reuses
/// the content's radius rounds tighter than the corner it hugs and leaves the ground showing as a
/// dark crescent in each corner. Five of the seven rectangular sites did exactly that, because a
/// bare `Shape` parameter asks every call site to know a geometry rule that nothing states
/// (upstream #134). Passing the CONTENT's radius and letting the ring derive its own removes the
/// question. The shape initializer stays for `Capsule`, which is unaffected: a capsule offset
/// outward is still a capsule.
struct MediaFocusRing<Shape: InsettableShape>: View {
    let shape: Shape
    let isFocused: Bool

    /// How far outside the content the ring sits. Also its stroke width, since `strokeBorder`
    /// strokes inward from the path: the stroke therefore spans exactly the gap it is padded into,
    /// and its inner edge lands on the content's own edge.
    static var outset: CGFloat {
        #if os(tvOS)
        2
        #else
        4
        #endif
    }

    @Environment(\.appearanceTheme) private var appearanceTheme

    var body: some View {
        #if os(tvOS)
        let edge = FocusStroke.artworkColor
        let glow = Color.clear
        #else
        let edge = appearanceTheme.palette.focus.color
        let glow = edge.opacity(isFocused ? 0.32 : 0)
        #endif
        shape
            .strokeBorder(edge, lineWidth: Self.outset)
            .padding(-Self.outset)
            .shadow(color: glow, radius: 9)
            .opacity(isFocused ? 1 : 0)
            .animation(FocusResponse.card.animation, value: isFocused)
            .accessibilityHidden(true)
    }
}

extension MediaFocusRing where Shape == RoundedRectangle {

    /// Rings a rounded-rectangular content of `cornerRadius`, staying concentric with it.
    init(cornerRadius: CGFloat, isFocused: Bool) {
        self.init(
            shape: RoundedRectangle(cornerRadius: cornerRadius + MediaFocusRing.outset),
            isFocused: isFocused
        )
    }
}

/// The on-panel focus stroke, the sibling of ``MediaFocusRing``. The two widths look like drift and
/// are not: the ring is drawn OUTSIDE artwork it must not cover, so it owns the space it is padded
/// into, while this one is drawn INSIDE a panel's own edge, where that would eat the padding the
/// content is laid out against. What was drift is that three rows carried 2 and one card carried 4
/// against 36 at 3 (upstream #134).
enum FocusStroke {
    /// Width of the stroke on a panel, a row, a tile or a chip.
    #if os(tvOS)
    static let width: CGFloat = 1.5
    static let artworkColor = Color.white.opacity(0.35)
    static var style: AnyShapeStyle { AnyShapeStyle(Color.primary.opacity(0.35)) }
    #else
    static let width: CGFloat = 3
    static var style: AnyShapeStyle { AnyShapeStyle(.tint) }
    #endif
}

extension View {

    /// Draws the app's focus stroke on this view's own edge.
    func focusStroke<S: InsettableShape>(_ shape: S, isFocused: Bool) -> some View {
        overlay(FocusStrokeOverlay(shape: shape, isFocused: isFocused))
    }

    /// Convenience for the common rounded-rectangular panel.
    func focusStroke(cornerRadius: CGFloat, isFocused: Bool) -> some View {
        focusStroke(RoundedRectangle(cornerRadius: cornerRadius), isFocused: isFocused)
    }
}

private struct FocusStrokeOverlay<Shape: InsettableShape>: View {
    let shape: Shape
    let isFocused: Bool
    @Environment(\.usesFlatControlFocus) private var usesFlatControlFocus

    var body: some View {
        shape
            .strokeBorder(FocusStroke.style, lineWidth: FocusStroke.width)
            .opacity(isFocused && !usesFlatControlFocus ? 1 : 0)
    }
}
