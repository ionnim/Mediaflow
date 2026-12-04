import SwiftUI

struct AppBackgroundView: View {
    let style: BackgroundStyle

    var body: some View {
        switch style {
        case .graphiteGlass:
            GraphiteGlassBackground()
        case .oledBlack:
            Color.black.ignoresSafeArea()
        }
    }
}

#if os(iOS)
extension BackgroundStyle {
    var mobileSurface: Color {
        switch self {
        case .graphiteGlass: Color.Theme.mobilePageBackground(light: .secondarySystemGroupedBackground)
        case .oledBlack: .black
        }
    }
}
#endif
