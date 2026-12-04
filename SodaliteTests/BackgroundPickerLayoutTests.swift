import CoreGraphics
import Testing
@testable import Mediaflow

@Suite("Background picker layout")
struct BackgroundPickerLayoutTests {
    @Test("tvOS uses two uniform columns")
    func tvOSColumns() {
        #expect(BackgroundPickerLayout.tvOSColumnCount == 2)
        #expect(BackgroundPickerLayout.columnSpacing == 24)
    }

    @Test("tiles reserve stable preview and metadata regions")
    func tileRegions() {
        #expect(
            abs(BackgroundPickerLayout.previewAspectRatio - 16.0 / 9.0)
                < 0.0001
        )
        #if os(tvOS)
        #expect(BackgroundPickerLayout.metadataHeight == BackgroundPickerLayout.tvOSMetadataHeight)
        #else
        #expect(BackgroundPickerLayout.metadataHeight == BackgroundPickerLayout.iOSMetadataHeight)
        #endif
    }
}
