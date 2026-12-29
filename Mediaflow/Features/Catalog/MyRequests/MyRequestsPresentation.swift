import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

enum MyRequestsPresentationPolicy {
    /// `profileLocked`: a profile picker or PIN entry is up or due. The events belong to the profile
    /// behind it, so they wait until that profile has been let in.
    static func shouldPresent(unseen: Int, authenticated: Bool, loading: Bool, modalActive: Bool, profileLocked: Bool) -> Bool {
        unseen > 0 && authenticated && !loading && !modalActive && !profileLocked
    }

    /// Anything already presented (player, What's New, profile picker): a second cover would fail
    /// silently, and the panel must never land on top of playback.
    @MainActor
    static var isModalActive: Bool {
        if PlayerModalPresence.isPlayerActive { return true }
        #if os(macOS)
        // AppKit has no modal chain to walk: a SwiftUI sheet on a Mac is a child window, and the
        // player answers for itself above. Nothing else here can be covered by one.
        return false
        #else
        let root = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?
            .windows.first { $0.isKeyWindow }?
            .rootViewController
        return root?.presentedViewController != nil
        #endif
    }
}

/// What the panel does on each user or system step. Navigation waits for the cover to be gone,
/// because a detail cover cannot present while the panel is still on screen.
struct MyRequestsPanelFlow {
    enum Action: Equatable {
        case none
        case dismissPanel
        case navigate(String)
    }

    struct Dismissal: Equatable {
        let markSeen: Bool
        let deepLink: String?
    }

    private var pendingItemID: String?
    private var silent = false

    mutating func watch(_ itemID: String) -> Action {
        pendingItemID = itemID
        return .dismissPanel
    }

    mutating func bannerOpened(_ itemID: String, panelPresented: Bool) -> Action {
        guard panelPresented else { return .navigate(itemID) }
        pendingItemID = itemID
        return .dismissPanel
    }

    /// Leaving the app, or a profile picker or PIN entry that is due, takes the panel down without
    /// counting it as read, so it comes back once the profile is let in.
    mutating func closeUnread(panelPresented: Bool) -> Action {
        guard panelPresented else { return .none }
        silent = true
        return .dismissPanel
    }

    mutating func panelDidDismiss() -> Dismissal {
        defer {
            pendingItemID = nil
            silent = false
        }
        return Dismissal(markSeen: !silent, deepLink: silent ? nil : pendingItemID)
    }
}

private struct MyRequestsTickKey: Equatable {
    let scope: String?
    let seerrUserID: Int?
    let active: Bool
}

/// Drives the my-requests watcher from AppRouter: foreground, Seerr connect, profile switch, a
/// 10-minute tick while in front, request edits, and shows the hint panel once nothing else is up.
private struct MyRequestsPresentation: ViewModifier {
    let profileLocked: Bool
    @Environment(\.appState) private var appState
    @Environment(\.dependencies) private var dependencies
    #if os(macOS)
    @Environment(\.scenePhase) private var scenePhase
    #endif
    /// Off UIApplication's notifications, not scenePhase: the player over the router makes this view
    /// disappear, and a disappeared view sees no phase change (CAT-210, same cause as upstream #237).
    @State private var isForeground = MyRequestsPresentation.appIsActiveNow()
    @State private var flow = MyRequestsPanelFlow()
    @State private var retryPending = false
    #if os(iOS) || os(tvOS)
    @State private var panelAccount: WatchlistRequestAccount?
    @State private var displayedPremieres: [SeasonPremiere] = []
    #endif

    private var isPresented: Bool { appState.isMyRequestsPanelPresented }
    private var noticeCount: Int {
        #if os(iOS) || os(tvOS)
        watcher.unseenEvents.count + dependencies.pendingSeasonPremieres.count
        #else
        watcher.unseenEvents.count
        #endif
    }

    private static func appIsActiveNow() -> Bool {
        #if os(macOS)
        true
        #else
        UIApplication.shared.applicationState == .active
        #endif
    }

    private var presentedBinding: Binding<Bool> {
        Binding(
            get: { appState.isMyRequestsPanelPresented },
            set: { appState.isMyRequestsPanelPresented = $0 }
        )
    }

    private var watcher: MyRequestsWatcher { dependencies.myRequestsWatcher }

    func body(content: Content) -> some View {
        content
            .task(id: MyRequestsTickKey(
                scope: dependencies.myRequestsScope,
                seerrUserID: dependencies.myRequestsSeerrUserID,
                active: isForeground
            )) {
                watcher.reloadForActiveProfile()
                await dependencies.syncAppIconBadge()
                guard isForeground, dependencies.myRequestsSeerrUserID != nil else { return }
                while !Task.isCancelled {
                    await watcher.refresh()
                    evaluate()
                    try? await Task.sleep(for: .seconds(10 * 60))
                }
            }
            #if !os(macOS)
            // The launch activation can come before this view subscribes, so read the state once more.
            .onAppear { isForeground = Self.appIsActiveNow() }
            #endif
            .onReceive(NotificationCenter.default.publisher(for: .seerrRequestsDidChange)) { _ in
                Task {
                    await watcher.refresh()
                    if watcher.isEnabled, watcher.hasOwnRequests {
                        await MyRequestsNotifier.requestAuthorizationIfUndetermined()
                        await dependencies.syncAppIconBadge()
                    }
                    evaluate()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .playerModalPresenceDidChange)) { _ in
                evaluate()
            }
            .onReceive(NotificationCenter.default.publisher(for: .myRequestNotificationOpened)) { note in
                guard let itemID = note.userInfo?["itemID"] as? String else { return }
                perform(flow.bannerOpened(itemID, panelPresented: isPresented))
            }
            .onChange(of: noticeCount) { _, _ in evaluate() }
            #if os(iOS) || os(tvOS)
            .onChange(of: dependencies.watchlistRequestAccount) { _, account in
                if account != panelAccount { perform(flow.closeUnread(panelPresented: isPresented)) }
            }
            #endif
            .onChange(of: appState.isAuthenticated && !appState.isLoading) { _, ready in
                if ready { evaluate() }
            }
            .onChange(of: profileLocked) { _, locked in
                if locked { perform(flow.closeUnread(panelPresented: isPresented)) } else { evaluate() }
            }
            #if os(macOS)
            .onChange(of: scenePhase) { _, phase in
                isForeground = phase == .active
                if phase == .background { perform(flow.closeUnread(panelPresented: isPresented)) }
            }
            #else
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                isForeground = false
                #if os(tvOS)
                // The screensaver can make the app inactive without sending it to the background.
                perform(flow.closeUnread(panelPresented: isPresented))
                #endif
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                isForeground = true
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                perform(flow.closeUnread(panelPresented: isPresented))
                #if os(tvOS)
                if watcher.isEnabled { MyRequestsBackgroundRefresh.schedule() }
                #endif
            }
            #endif
            .menuPresentation(isPresented: presentedBinding, onDismiss: {
                let dismissal = flow.panelDidDismiss()
                #if os(iOS) || os(tvOS)
                let owner = panelAccount
                let shown = Set(displayedPremieres.map(\.id))
                panelAccount = nil
                displayedPremieres = []
                guard owner == dependencies.watchlistRequestAccount else { return }
                if dismissal.markSeen, let owner {
                    watcher.premieres.acknowledge(shown, for: owner)
                }
                #endif
                if dismissal.markSeen { clear() }
                if let itemID = dismissal.deepLink {
                    appState.openDeepLink(.item(DeepLinkRoute(itemID: itemID, autoPlay: false)))
                } else if dismissal.markSeen {
                    // A scan can finish while the availability panel is already visible.
                    evaluate()
                }
            }) {
                #if os(iOS) || os(tvOS)
                if panelAccount == dependencies.watchlistRequestAccount {
                    MyRequestsHintView(
                        events: watcher.unseenEvents, premieres: displayedPremieres,
                        onDone: { appState.isMyRequestsPanelPresented = false }
                    )
                }
                #else
                MyRequestsHintView(
                    events: watcher.unseenEvents,
                    onWatch: { itemID in perform(flow.watch(itemID)) },
                    onDone: { appState.isMyRequestsPanelPresented = false }
                )
                #endif
            }
    }

    private func evaluate() {
        guard isForeground, !isPresented, noticeCount > 0 else { return }
        let modalActive = MyRequestsPresentationPolicy.isModalActive
        if MyRequestsPresentationPolicy.shouldPresent(
            unseen: noticeCount,
            authenticated: appState.isAuthenticated,
            loading: appState.isLoading,
            modalActive: modalActive,
            profileLocked: profileLocked
        ) {
            #if os(iOS) || os(tvOS)
            panelAccount = dependencies.watchlistRequestAccount
            displayedPremieres = dependencies.pendingSeasonPremieres
            #endif
            appState.isMyRequestsPanelPresented = true
        } else if modalActive, !profileLocked, !PlayerModalPresence.isPlayerActive, !retryPending {
            // What's New or a picker is up and has no close signal of its own: look again shortly.
            retryPending = true
            Task {
                try? await Task.sleep(for: .seconds(3))
                retryPending = false
                evaluate()
            }
        }
    }

    private func perform(_ action: MyRequestsPanelFlow.Action) {
        switch action {
        case .none:
            break
        case .dismissPanel:
            appState.isMyRequestsPanelPresented = false
        case .navigate(let itemID):
            clear()
            appState.openDeepLink(.item(DeepLinkRoute(itemID: itemID, autoPlay: false)))
        }
    }

    private func clear() {
        watcher.markAllSeen()
        Task { await dependencies.syncAppIconBadge() }
    }
}

extension View {
    func myRequestsPresentation(profileLocked: Bool) -> some View {
        modifier(MyRequestsPresentation(profileLocked: profileLocked))
    }
}
