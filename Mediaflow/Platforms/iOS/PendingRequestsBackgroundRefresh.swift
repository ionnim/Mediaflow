import Foundation
import UIKit

/// iOS accepts one pending BGAppRefreshTask per app. Keep both launch IDs for
/// upgrades, but submit only the shared one, independent of notification consent.
@MainActor
enum MediaflowBackgroundRefresh {
    private static let legacy = BackgroundRefreshTask(
        identifier: "\(AppBrand.bundleIdentifier).pendingRequestsRefresh"
    )
    private static let shared = BackgroundRefreshTask(identifier: MyRequestsBackgroundRefresh.identifier)
    private static var running = false

    static func register(_ dependencies: DependencyContainer) {
        for task in [shared, legacy] {
            task.registerOperation {
                guard !running else { return true }
                running = true
                defer { running = false }
                let previous = WidgetAccess.shared.refreshInterval
                schedule(dependencies, continuing: true)
                if previous != nil, !UIApplication.shared.isProtectedDataAvailable {
                    LogTap.shared.note("[Widgets] Protected data unavailable. Refresh deferred.")
                    return true
                }
                let finished: Void? = await Deadline.race(.seconds(24)) {
                    await refresh(dependencies, whileBackground: {
                        UIApplication.shared.applicationState == .background
                            && UIApplication.shared.isProtectedDataAvailable
                    })
                }
                if previous != WidgetAccess.shared.refreshInterval, UIApplication.shared.applicationState == .background {
                    schedule(dependencies, continuing: true)
                }
                if previous != nil, finished == nil { LogTap.shared.note("[Widgets] Background refresh interrupted.") }
                return finished != nil
            }
        }
    }

    static func interval(widgets: TimeInterval?, personal: Bool, pending: Bool) -> TimeInterval? {
        guard personal || pending else { return widgets }
        return min(widgets ?? .infinity, shared.earliestInterval)
    }

    private static func hasSession(_ profile: ProfileRef, in dependencies: DependencyContainer) -> Bool {
        let key = KeychainKeys.rememberedSeerr(jellyfinServerID: profile.serverID, jellyfinUserID: profile.userID)
        return (try? dependencies.keychainService.loadData(for: key)) != nil
    }

    static func schedule(_ dependencies: DependencyContainer, continuing: Bool = false) {
        let preferences = dependencies.seerrNotificationPreferences
        var personal = dependencies.myRequestsWatcher.isEnabled
        if continuing, !personal {
            if !UIApplication.shared.isProtectedDataAvailable {
                personal = true // Defer the decision until the protected profile is readable.
            } else if let profile = dependencies.activeProfileRef(), let scope = dependencies.myRequestsScope {
                personal = preferences.notifyMyRequests(scope: scope) && hasSession(profile, in: dependencies)
            }
        }
        legacy.cancel()
        guard let interval = interval(widgets: WidgetAccess.shared.refreshInterval, personal: personal,
                                      pending: preferences.notifyPendingRequests) else {
            shared.cancel()
            return
        }
        var request = shared
        request.earliestInterval = interval
        request.schedule()
    }

    static func refresh(
        _ dependencies: DependencyContainer, access: WidgetAccess = .shared,
        configurations: @MainActor () async -> Set<ShelfKind>? = WidgetAccess.installed,
        whileBackground: @escaping @MainActor () -> Bool
    ) async {
        guard whileBackground(), !Task.isCancelled, let profile = dependencies.activeProfileRef() else { return }
        // A suspended app may now be on a different LAN. Invalidate the old
        // address proof before either client can send authenticated requests.
        if dependencies.jellyfinClient.accessToken != nil, dependencies.verifiesServerIdentity {
            dependencies.appDidReturnFromBackground()
        }
        let widgets = await BackgroundWidgets.prepare(dependencies, access: access, configurations: configurations,
                                                      whileBackground: whileBackground)
        guard !Task.isCancelled, whileBackground(), dependencies.isActiveProfile(profile) else { return }

        let preferences = dependencies.seerrNotificationPreferences
        let notify = preferences.notifyPendingRequests
            || dependencies.myRequestsScope.map(preferences.notifyMyRequests) == true
        // Both the alerts and the widgets need the same Seerr session. Restore it
        // once, concurrently with Jellyfin, without inheriting a global cookie.
        let restore = Task { @MainActor in
            guard notify || widgets?.needsCatalog == true, !Task.isCancelled,
                  whileBackground(), dependencies.isActiveProfile(profile),
                  dependencies.appState?.isSeerrConnected == false else { return }
            if dependencies.isRestoringSeerrForActiveProfile {
                _ = await BackgroundRefreshTask.waitFor { !dependencies.isRestoringSeerrForActiveProfile }
                return
            }
            guard hasSession(profile, in: dependencies) else { return }
            await dependencies.restoreSeerrSessionForBackgroundLaunch(allowLegacyFallback: false)
        }
        await withTaskCancellationHandler {
            async let snapshots: Void? = widgets?.refresh(afterSeerr: restore)
            await restore.value
            if notify, !Task.isCancelled, whileBackground(), dependencies.isActiveProfile(profile) {
                async let personal: Void = refreshPersonal(dependencies)
                async let pending: Void = refreshPending(dependencies, profile: profile)
                _ = await (personal, pending)
            }
            _ = await snapshots
        } onCancel: { restore.cancel() }
    }

    private static func refreshPersonal(_ dependencies: DependencyContainer) async {
        let watcher = dependencies.myRequestsWatcher
        guard watcher.isEnabled, !Task.isCancelled else { return }
        watcher.reloadForActiveProfile()
        await watcher.refresh()
        if !Task.isCancelled { await dependencies.syncAppIconBadge() }
    }

    private static func refreshPending(_ dependencies: DependencyContainer, profile: ProfileRef) async {
        guard dependencies.seerrNotificationPreferences.notifyPendingRequests,
              dependencies.pendingRequestsMonitor.isEligible(), dependencies.isActiveProfile(profile),
              !Task.isCancelled else { return }
        await PendingRequestsSync.refreshAndSync(
            monitor: dependencies.pendingRequestsMonitor,
            preferences: dependencies.seerrNotificationPreferences,
            jellyfinServerID: profile.serverID,
            jellyfinUserID: profile.userID,
            syncBadge: { await dependencies.syncAppIconBadge() }
        )
    }
}
