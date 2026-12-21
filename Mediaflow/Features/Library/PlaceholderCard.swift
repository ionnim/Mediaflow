import SwiftUI

/// The not-yet-loaded cell of a sparse grid (upstream #86): the card's footprint, no content.
struct PlaceholderCard: View {
    let style: MediaCardStyle
    let isFocused: Bool
    var artworkSize: CGSize?
    var presentation: MediaCardPresentation = .standard

    @Environment(\.dependencies) private var dependencies
    @Environment(\.horizontalSizeClass) private var hSizeClass

    private var size: CGSize {
        if let artworkSize { return artworkSize }
        let base = LayoutMetrics.current(hSizeClass).size(for: style)
        let scale = presentation.scale(for: style, cardScale: dependencies.appearancePreferences.cardScale)
        return CGSize(width: base.width * scale, height: base.height * scale)
    }

    var body: some View {
        let cornerRadius = presentation.cornerRadius(for: style)
        VStack(alignment: .leading, spacing: 8) {
            surface
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                .overlay(MediaFocusRing(cornerRadius: cornerRadius, isFocused: isFocused))
            if artworkSize == nil && presentation == .standard {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: " ").font(.caption)
                    Text(verbatim: " ").font(.caption2)
                }
            }
        }
        .frame(width: size.width)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var surface: some View {
        #if os(iOS) || os(tvOS)
        MobileLoadingArtwork()
        #else
        Rectangle().fill(Color.Theme.surface)
        #endif
    }
}
