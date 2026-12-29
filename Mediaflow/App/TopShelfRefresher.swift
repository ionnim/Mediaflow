#if os(tvOS)
import TVServices
import UIKit
#endif

/// Tells tvOS the Top Shelf's backing data changed, so it re-asks the extension instead of
/// serving its last snapshot until its own refresh cycle comes around. No-op off tvOS: the
/// iOS target compiles the same sources and has no shelf.
enum TopShelfRefresher {
    /// Cheap and idempotent, so call sites fire it unconditionally rather than diffing against
    /// what the shelf currently shows.
    ///
    /// Ask tvOS to reload when the artwork and previews are available. Concurrent changes
    /// are coalesced by TopShelfPrerender.
    nonisolated static func invalidate() {
        #if os(tvOS)
        Task.detached(priority: .utility) {
            await refresh()
        }
        #endif
    }

    /// `invalidate()` for a caller that has to know when it is done, such as one holding a
    /// background task open for it.
    nonisolated static func refresh() async {
        #if os(tvOS)
        await TopShelfPrerender.run()
        TVTopShelfContentProvider.topShelfContentDidChange()
        #endif
    }

    #if os(tvOS)
    /// Keep a refresh alive briefly on the way to Home. Premiere dates may have changed
    /// since launch and tvOS may have evicted cached artwork or previews.
    @MainActor private static var suspensionAssertion = UIBackgroundTaskIdentifier.invalid

    @MainActor static func refreshBeforeSuspension() {
        guard suspensionAssertion == .invalid else { return }
        suspensionAssertion = UIApplication.shared.beginBackgroundTask(withName: "topshelf-suspend") {
            MainActor.assumeIsolated { endSuspensionAssertion() }
        }
        Task { @MainActor in
            await refresh()
            endSuspensionAssertion()
        }
    }

    @MainActor private static func endSuspensionAssertion() {
        guard suspensionAssertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(suspensionAssertion)
        suspensionAssertion = .invalid
    }
    #endif
}
