import SwiftUI

struct MobileHeroLayout: DynamicProperty {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var isPortrait: Bool { horizontalSizeClass == .compact && verticalSizeClass == .regular }
    var titleSize: CGFloat { horizontalSizeClass == .compact ? 28 : 40 }
    var rowInset: CGFloat { LayoutMetrics.current(horizontalSizeClass).rowInset }
    var trailingInset: CGFloat { horizontalSizeClass == .compact ? rowInset : 160 }
    var pagerBottomInset: CGFloat { isPortrait ? 12 : Self.detailsBottomInset }
    var pagerLeadingInset: CGFloat { isPortrait ? 0 : rowInset + Self.widePagerInset }
    static let detailsBottomInset: CGFloat = 52
    static let widePagerInset: CGFloat = 8
    static let wideArtworkAspectRatio: CGFloat = 16.0 / 9.0

    static var artworkShade: some View {
        LinearGradient(stops: [.init(color: .clear, location: 0.3), .init(color: .black.opacity(0.8), location: 1)],
                       startPoint: .top, endPoint: .bottom)
            .allowsHitTesting(false)
    }

    func bannerBox(in viewport: CGSize) -> some View {
        let height = isPortrait ? viewport.width * 1.62
            : Self.wideArtworkHeight(in: viewport, compactHeight: verticalSizeClass == .compact)
        return Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: max(1, height))
    }

    static func wideArtworkHeight(in viewport: CGSize, compactHeight: Bool) -> CGFloat {
        let heightFraction: CGFloat = compactHeight ? 0.94 : 0.70
        return min(viewport.width / wideArtworkAspectRatio, viewport.height * heightFraction)
    }
}

struct MobileHeroPager: View {
    let count: Int
    let index: Int
    let isTiming: Bool
    let progress: (Date) -> CGFloat
    let pageTitle: (Int) -> String
    let onSelect: (Int) -> Void
    var onHover: (Bool) -> Void = { _ in }

    private static let dot: CGFloat = 7
    private static let track: CGFloat = 26
    static let height = dot * 3

    var body: some View {
        if count > 1 {
            HStack(spacing: 8) {
                ForEach(0..<count, id: \.self) { page in
                    let selected = page == index
                    Button { onSelect(page) } label: {
                        Capsule()
                            .fill(.white.opacity(0.4))
                            .frame(width: selected ? Self.track : Self.dot, height: Self.dot)
                            .overlay(alignment: .leading) {
                                if selected {
                                    TimelineView(.animation(paused: !isTiming)) { context in
                                        Capsule()
                                            .fill(.white)
                                            .frame(width: max(Self.dot, Self.track * progress(context.date)))
                                    }
                                }
                            }
                            .contentShape(Rectangle().inset(by: -4))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: pageTitle(page)))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .animation(.easeInOut(duration: 0.3), value: selected)
                }
            }
            .padding(.horizontal, Self.dot * 1.4)
            .padding(.vertical, Self.dot)
            .background(.ultraThinMaterial, in: Capsule())
            .onHover(perform: onHover)
        }
    }
}
