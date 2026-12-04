import Foundation
import Testing
@testable import Mediaflow

struct AppTabDownloadsTests {
    @Test func theTabAppearsOnlyWithDownloads() {
        #if os(iOS)
        #expect(AppTab.probedTabs(hasMusic: false, hasDownloads: true).contains(.downloads))
        #endif
        #expect(!AppTab.probedTabs(hasMusic: false, hasDownloads: false).contains(.downloads))
        #expect(!AppTab.baseTabs.contains(.downloads))
    }
}
