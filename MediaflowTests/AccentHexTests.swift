import Testing
import SwiftUI
import UIKit
@testable import Mediaflow

struct AccentHexTests {
    @Test("the AccentColor asset follows the appearance", arguments: [false, true])
    func accentAssetMatchesInterface(dark: Bool) throws {
        let asset = try #require(UIColor(named: "AccentColor"),
                                 "AccentColor.colorset is missing from the host bundle")
        let scheme: ColorScheme = dark ? .dark : .light
        let theme = ResolvedAppearanceTheme(background: .graphiteGlass, colorScheme: scheme)
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
        asset.resolvedColor(with: UITraitCollection { $0.userInterfaceStyle = dark ? .dark : .light })
            .getRed(&red, green: &green, blue: &blue, alpha: nil)
        let control = theme.palette.control
        #expect(Double(red) == control.red)
        #expect(Double(green) == control.green)
        #expect(Double(blue) == control.blue)
    }
}
