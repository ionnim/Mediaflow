import Foundation

/// When the tvOS tab bar may be rebuilt, and when it must be left alone.
///
/// **Rebuilding the tab list throws away the Settings tab's navigation stack** (device-verified in
/// upstream #62, which is why the tab-visibility screen commits its edits in `onDisappear`). Three
/// sites re-probe the optional Music tab and write the result: the server switch, a
/// login completion, and the outage recovery of upstream #122. Each carried its own idea of when to
/// publish, and the login one published unconditionally, twice: it cleared to the base set at once
/// and put the probed set back a round trip later. Finishing "Add another profile" therefore
/// rebuilt the bar under an open Settings screen and stranded the user on the settings root
/// (upstream #141).
///
/// Both decisions return nil for "publish nothing", so a probe that confirms what is already on
/// screen costs no rebuild at all.
enum OptionalTabPolicy {

    /// The set to publish BEFORE a login completion's probe returns, or nil to leave the bar alone.
    ///
    /// On a different server, discard optional content until the new library probe completes.
    /// The Live TV tab remains available for the active profile's local channels.
    static func setToPublishBeforeLoginProbe(
        onScreen: [AppTab],
        probedServerID: String?,
        activeServerID: String?
    ) -> [AppTab]? {
        guard probedServerID != activeServerID else { return nil }
        return onScreen == AppTab.baseTabs ? nil : AppTab.baseTabs
    }

    /// The set to publish once a probe has returned, or nil if it confirms what is on screen.
    ///
    /// One assignment, never two: two insertions rebuild the bar twice and strand the first item on
    /// tvOS's gray icon template.
    static func setToPublishAfterProbe(
        onScreen: [AppTab],
        hasMusic: Bool
    ) -> [AppTab]? {
        let probed = AppTab.probedTabs(hasMusic: hasMusic)
        return probed == onScreen ? nil : probed
    }
}
