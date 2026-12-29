import Foundation
import Testing
@testable import Mediaflow

struct AppTabDownloadsTests {
    #if os(iOS)
    @MainActor @Test func mobileTabsIncludeTheLibraryButDoNotDuplicateItsDownloads() {
        #expect(TabRootView.mobileTabs == [.home, .mediaLibrary, .catalog, .liveTV, .search])
    }

    @MainActor @Test func downloadActivityQueuesLibraryNavigationEvenBeforeSessionRestore() throws {
        let destination = try #require(DeepLinkRequest.Destination.parse(DownloadActivityAttributes.downloadsURL))
        let state = AppState()
        #expect(destination == .libraryDownloads)
        #expect(state.openDeepLink(destination))
        let request = try #require(state.pendingLibraryDownloadsLink)
        #expect(!state.isResolvingDeepLink)
        #expect(state.pendingItemLink == nil)
        state.completeDeepLink(request.id)
        #expect(state.pendingLibraryDownloadsLink == nil)
    }

    @MainActor @Test(arguments: ["https://downloads", "mediaflow://downloads/extra", "mediaflow://downloads?item=1"])
    func downloadActivityLinkIsAnExactLocalRoute(_ rawURL: String) throws {
        let url = try #require(URL(string: rawURL))
        #expect(DeepLinkRequest.Destination.parse(url) == nil)
    }
    #endif

    @Test func platformTabsKeepTheirOrder() {
        #if os(tvOS)
        #expect(AppTab.baseTabs == [.home, .mediaLibrary, .catalog, .liveTV, .search, .settings])
        #elseif os(iOS)
        #expect(AppTab.baseTabs == [.home, .mediaLibrary, .catalog, .liveTV, .search])
        #else
        #expect(AppTab.baseTabs == [.home, .liveTV, .catalog, .search])
        #endif
        #expect(AppTab.hideableCases == AppTab.baseTabs.filter(\.isHideable))
    }
}
