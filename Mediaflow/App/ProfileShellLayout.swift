import Foundation

/// What the shell looks like for the profile on screen. Profiles carry their own tabs and navigation
/// style, and a switch that changes either rebuilds the shell under whatever screen was open, which
/// tears down a Settings stack mid-navigation (upstream #62, #141). Landing on Home gives that switch a
/// defined destination. A switch between two profiles with the same shell rebuilds nothing and stays.
struct ProfileShellLayout: Equatable {
    let profile: ProfileKey?
    let tabs: [ShellTab]
    let style: AppearancePreferences.NavigationStyle

    /// Whether a profile switch pops the Settings stack. Gated screens such as Parental Controls,
    /// Servers, iCloud, Tabs, and Seerr ask for the PIN when opened. Close settings when switching
    /// to a profile that would have needed the PIN to open the current screen.
    /// Where the new profile's escapes need no PIN, nothing on the stack was locked and it stays, so
    /// adding a profile still returns to the screen it started from (upstream #141).
    static func switchResetsSettings(from old: ProfileKey?, to new: ProfileKey?, escapesGated: Bool) -> Bool {
        guard let old, let new, old != new else { return false }
        return escapesGated
    }

    /// Refresh the guide for same-server profile switches without a login notification.
    static func switchRefreshesGuide(from old: ProfileKey?, to new: ProfileKey?) -> Bool {
        guard let old, let new else { return false }
        return old.serverID == new.serverID && old.userID != new.userID
    }

    static func switchLandsOnHome(from old: ProfileShellLayout, to new: ProfileShellLayout) -> Bool {
        guard let before = old.profile, let after = new.profile, before != after else { return false }
        return old.tabs != new.tabs || old.style != new.style
    }

    /// The tab to select once a shell change is published. A switch that changed the shell lands on
    /// Home, and hiding the tab the viewer is standing on has to land somewhere that still exists.
    static func landingTab(current: ShellTab, tabs: [ShellTab], landsOnHome: Bool) -> ShellTab {
        landsOnHome || !tabs.contains(current) ? .home : current
    }

    /// One `shellLayout` change, resolved into whether to land on Home and which layout to keep
    /// comparing later changes against.
    ///
    /// Visibility, pinned libraries and profile counts may arrive after the profile switch.
    /// Keep the previous layout until the shell settles or the viewer navigates.
    ///
    /// The caller drops the latch once the viewer navigates: after that, a tab appearing is the
    /// viewer's own doing and not the switch's.
    static func resolveSwitch(previous: ProfileShellLayout,
                              current: ProfileShellLayout,
                              armedOrigin: ProfileShellLayout?) -> (landsOnHome: Bool, origin: ProfileShellLayout?) {
        if previous.profile != current.profile {
            guard previous.profile != nil, current.profile != nil else { return (false, nil) }
            return switchLandsOnHome(from: previous, to: current) ? (true, nil) : (false, previous)
        }
        guard let origin = armedOrigin else { return (false, nil) }
        return switchLandsOnHome(from: origin, to: current) ? (true, nil) : (false, origin)
    }
}
