import Testing
@testable import Mediaflow

/// upstream #141: finishing "Add another profile" rebuilt the tvOS tab list twice, which throws the
/// Settings tab's navigation stack away (device-verified in upstream #62) and left the reporter on
/// the settings root with a navigation bar that took focus but would not move sideways.
///
/// The unit under test is the rebuild COUNT, so the scenarios below replay the two decisions in the
/// order TabRootView makes them and collect what would reach the bar.
struct OptionalTabPolicyTests {

    /// Every tab set a login completion would publish, in order. Empty means the bar is untouched.
    private func loginPublications(
        onScreen: [AppTab],
        probedServerID: String?,
        activeServerID: String?,
        hasMusic: Bool
    ) -> [[AppTab]] {
        var current = onScreen
        var published: [[AppTab]] = []
        if let dropped = OptionalTabPolicy.setToPublishBeforeLoginProbe(
            onScreen: current,
            probedServerID: probedServerID,
            activeServerID: activeServerID
        ) {
            current = dropped
            published.append(dropped)
        }
        if let probed = OptionalTabPolicy.setToPublishAfterProbe(
            onScreen: current,
            hasMusic: hasMusic
        ) {
            current = probed
            published.append(probed)
        }
        return published
    }

    private let base: [AppTab] = [.home, .mediaLibrary, .catalog, .liveTV, .search, .settings]
    private let previousTVTabs: [AppTab] = [.home, .mediaLibrary, .catalog, .liveTV, .music, .search, .settings]

    // MARK: - The assembled sets

    @Test("the base set is every tab that does not depend on a server probe")
    func baseSet() {
        #expect(AppTab.baseTabs == base)
    }

    @Test("Apple TV keeps the iPad order when a server offers a music library")
    func probedOrder() {
        #expect(AppTab.probedTabs(hasMusic: false) == base)
        #expect(AppTab.probedTabs(hasMusic: true) == base)
    }

    // MARK: - upstream #141

    @Test("adding a profile on the server already probed rebuilds the bar zero times")
    func addProfileOnSameServerPublishesNothing() {
        let published = loginPublications(
            onScreen: base,
            probedServerID: "server-a",
            activeServerID: "server-a",
            hasMusic: true
        )
        #expect(published.isEmpty)
    }

    @Test("An outdated TV tab list is replaced in one publication")
    func staleMusicTabPublishesOnce() {
        let published = loginPublications(
            onScreen: previousTVTabs,
            probedServerID: "server-a",
            activeServerID: "server-a",
            hasMusic: false
        )
        #expect(published == [base])
    }

    @Test("a login that landed on another server drops the stale tabs before probing")
    func addServerDropsStaleTabsFirst() {
        let published = loginPublications(
            onScreen: previousTVTabs,
            probedServerID: "server-a",
            activeServerID: "server-b",
            hasMusic: true
        )
        #expect(published == [base])
    }

    @Test("nothing probed yet counts as another server")
    func firstLoginDropsFirst() {
        #expect(OptionalTabPolicy.setToPublishBeforeLoginProbe(
            onScreen: previousTVTabs,
            probedServerID: nil,
            activeServerID: "server-a"
        ) == AppTab.baseTabs)
    }

    @Test("a server change with nothing optional on screen still rebuilds nothing")
    func staleDropIsItselfDiffed() {
        #expect(OptionalTabPolicy.setToPublishBeforeLoginProbe(
            onScreen: AppTab.baseTabs,
            probedServerID: "server-a",
            activeServerID: "server-b"
        ) == nil)
    }

    // MARK: - Shared by all three probe sites

    @Test("a probe that confirms what is on screen publishes nothing")
    func unchangedProbeIsNoRebuild() {
        #expect(OptionalTabPolicy.setToPublishAfterProbe(
            onScreen: base,
            hasMusic: true
        ) == nil)
        #expect(OptionalTabPolicy.setToPublishAfterProbe(
            onScreen: AppTab.baseTabs,
            hasMusic: false
        ) == nil)
    }

    @Test("Apple TV drops the old Music tab even when the current server offers music")
    func migrationWithMusicLibrary() {
        #expect(OptionalTabPolicy.setToPublishAfterProbe(
            onScreen: previousTVTabs,
            hasMusic: true
        ) == base)
    }
}
