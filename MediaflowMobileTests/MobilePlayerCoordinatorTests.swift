import AetherEngine
import AVKit
import AVFoundation
import Foundation
import QuartzCore
import SwiftUI
import Testing
import UIKit
@testable import Mediaflow

/// Hosted iOS integration tests for ownership and UIKit placement. Direct resume and
/// both decode paths use the bundled sample. Other cases use an idle engine or mocked PlaybackInfo.
/// Actual automatic PiP and frame/audio continuity remain physical-device checks.
@MainActor
@Suite("Mobile player coordinator", .serialized)
struct MobilePlayerCoordinatorTests {
    private let coordinator = MobilePlayerCoordinator.shared

    @Test("Resting a finger on the timeline does not seek or interrupt playback")
    func timelineRequiresHorizontalMovement() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = try fixture.makeSession().model
        model.isLoading = false
        model.isPlaying = true
        model.progress = 0.4
        var drag = PlayerTimelineDrag()
        for offset in [CGSize.zero, CGSize(width: 2, height: 0), CGSize(width: 9, height: 18)] {
            drag.update(model, translation: offset, width: 300)
            #expect(!model.isScrubbing)
            drag.finish(model, commit: true)
            #expect(model.progress == 0.4 && model.isPlaying)
        }
    }

    @Test("The scrub anchor survives clock updates, rail resizing and direction changes")
    func timelineRelativeSeek() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = try fixture.makeSession().model
        model.isLoading = false
        model.progress = 0.5
        var drag = PlayerTimelineDrag()
        drag.update(model, translation: .zero, width: 400)
        model.progress = 0.51
        drag.update(model, translation: CGSize(width: 100, height: 2), width: 400)
        #expect(model.isScrubbing && model.displayedProgress == 0.75)
        #expect(model.progress == 0.51)
        drag.update(model, translation: CGSize(width: 0, height: 4), width: 380)
        #expect(model.displayedProgress == 0.5)
        drag.update(model, translation: CGSize(width: -100, height: 4), width: 380)
        #expect(model.displayedProgress == 0.25)
        drag.finish(model, commit: true)
        #expect(!model.isScrubbing && !model.isPlaying && model.progress == 0.25)
        drag.update(model, translation: CGSize(width: -200, height: 0), width: 400)
        #expect(model.displayedProgress == 0)
        drag.update(model, translation: CGSize(width: 350, height: 0), width: 400)
        #expect(model.displayedProgress == 1)
        drag.finish(model, commit: false)
        #expect(!model.isScrubbing && model.progress == 0.25)
    }

    @Test("A live drag starts on the rail and stays inside the recorded range")
    func liveTimelineDrag() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = try fixture.makeSession(live: true).model
        model.isLoading = false
        var drag = PlayerTimelineDrag()
        drag.update(model, translation: CGSize(width: -40, height: 0), width: 400)
        #expect(!model.isScrubbing)
        model.liveSeekableRange = 0...(model.liveDVRWindowSeconds * 0.5)
        model.behindLiveSeconds = model.liveDVRWindowSeconds * 0.25
        let start = model.liveDisplayedProgress
        drag.update(model, translation: CGSize(width: -40, height: 0), width: 400)
        #expect(abs(model.liveDisplayedProgress - (start - 0.1)) < 0.001)
        drag.update(model, translation: CGSize(width: -350, height: 0), width: 400)
        #expect(abs(model.liveDisplayedProgress - model.liveRail.availableFrom) < 0.001)
        drag.update(model, translation: CGSize(width: 340, height: 0), width: 400)
        #expect(abs(model.liveDisplayedProgress - model.liveRail.liveEdge) < 0.001)
        drag.finish(model, commit: false)
        #expect(!model.isScrubbing)
    }

    @Test("Only release proximity monitoring enabled for the call")
    func callProximityOwnership() {
        final class TestDevice: UIDevice {
            var enabled = false
            override var isProximityMonitoringEnabled: Bool {
                get { enabled }
                set { enabled = newValue }
            }
        }
        let device = TestDevice()
        let monitor = PhoneCallProximity()
        monitor.updateMonitoring(inCall: false, device: device)
        #expect(!device.enabled)
        monitor.updateMonitoring(inCall: true, device: device)
        monitor.updateMonitoring(inCall: true, device: device)
        #expect(device.enabled)
        monitor.updateMonitoring(inCall: false, device: device)
        #expect(!device.enabled)
        device.enabled = true
        monitor.updateMonitoring(inCall: true, device: device)
        monitor.updateMonitoring(inCall: false, device: device)
        #expect(device.enabled)
    }

    @Test("Extra buttons follow the profile in both orientations without changing haptic playback")
    func optionalButtons() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = try fixture.makeSession().model
        let portrait = PlayerTouchControls(viewModel: model, onDismiss: {}, tintColor: .white)
        let landscape = PlayerTouchControls(viewModel: model, onDismiss: {}, tintColor: .white, isLandscape: true)
        let prefs = model.preferences
        let initialHaptics = prefs.device.playbackHapticsEnabled
        #expect(model.showsDetailsButton && !model.showsMusicRecognitionButton)
        #expect(!portrait.showsHaptics && !landscape.showsHaptics)
        prefs.playerControls.setVisible(true, .musicRecognition, in: .transport)
        prefs.playerControls.setVisible(true, .playbackHaptics, in: .transport)
        #expect(portrait.showsHaptics == PlaybackHaptics.isPhone)
        #expect(landscape.showsHaptics == PlaybackHaptics.isPhone)
        prefs.playerControls.setVisible(false, .details, in: .transport)
        #expect(!model.showsDetailsButton && model.showsMusicRecognitionButton)
        prefs.playerControls.setVisible(false, .musicRecognition, in: .transport)
        #expect(!model.showsMusicRecognitionButton)
        prefs.playerControls.setVisible(false, .playbackHaptics, in: .transport)
        #expect(!portrait.showsHaptics && !landscape.showsHaptics)
        #expect(prefs.device.playbackHapticsEnabled == initialHaptics)
        prefs.playerControls = prefs.playerControls.restoringDefaults()
        #expect(model.showsDetailsButton && !model.showsMusicRecognitionButton)
        #expect(!portrait.showsHaptics && !landscape.showsHaptics)
    }

    @Test("The centre buttons apply separate intervals immediately and keep the controls available")
    func centerSkipButtons() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = try fixture.makeSession().model
        model.isLoading = false
        model.showControls = true
        model.preferences.skipBackwardSeconds = 5
        model.preferences.skipForwardSeconds = 15
        model.progress = 0.5
        #expect(model.centerControlOrder == [.skipBackwardButton, .playPauseButton, .skipForwardButton])
        model.activateControl(.skipBackwardButton)
        #expect(abs(model.progress - 0.45) < 0.001)
        #expect(!model.isPlaying && !model.isScrubbing && model.showControls)
        model.isPlaying = true
        model.activateControl(.skipForwardButton)
        model.activateControl(.skipForwardButton)
        #expect(abs(model.progress - 0.75) < 0.001)
        #expect(model.isPlaying && !model.isScrubbing && model.showControls)
        #expect(model.hudKind == nil)

        model.progress = 0.99
        model.activateControl(.skipForwardButton)
        #expect(model.progress == 1)
        model.progress = 0.02
        model.activateControl(.skipBackwardButton)
        #expect(model.progress == 0)
        model.isPlayingPreroll = true
        #expect(model.centerControlOrder == [.playPauseButton])
        model.activateControl(.skipForwardButton)
        #expect(model.progress == 0)
    }

    @Test("Double tap reports the configured jump and the distance to either boundary")
    func doubleTapSkipReportsClampedMovement() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = try fixture.makeSession().model
        model.preferences.skipBackwardSeconds = 20
        model.preferences.skipForwardSeconds = 15

        func expectSkip(direction: Int, from progress: Float, seconds expected: Double) {
            model.progress = progress
            model.skipFromDoubleTap(direction: direction)
            guard case .doubleTapSkip(let side, let actual) = model.hudKind else {
                Issue.record("Expected feedback on the tapped half")
                return
            }
            #expect(side == direction)
            #expect(abs(actual - expected) < 0.001)
            #expect(!model.showControls)
        }

        expectSkip(direction: -1, from: 0.5, seconds: 20)
        expectSkip(direction: 1, from: 0.5, seconds: 15)
        expectSkip(direction: -1, from: 0.02, seconds: 2)
        expectSkip(direction: 1, from: 0.95, seconds: 5)
    }

    @Test("Double taps accumulate only on the same side while feedback is visible")
    func doubleTapBurst() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = try fixture.makeSession().model
        model.progress = 0.65
        func tap(_ direction: Int, expected: Double) {
            model.skipFromDoubleTap(direction: direction)
            guard case .doubleTapSkip(let side, let total) = model.hudKind else {
                Issue.record("Expected double-tap feedback")
                return
            }
            #expect(direction == side)
            #expect(abs(total - expected) < 0.001)
        }
        tap(1, expected: 10)
        tap(1, expected: 20)
        tap(1, expected: 30)
        tap(1, expected: 35)
        #expect(abs(model.progress - 1) < 0.001)
        tap(-1, expected: 10)
        tap(-1, expected: 20)
        model.hudKind = nil
        tap(-1, expected: 10)
        #expect(abs(model.progress - 0.7) < 0.001)
    }

    @Test("Available quality options join the media group in both orientations and respect the player's layout")
    func mobileQualityPlacement() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = try fixture.makeSession().model
        let portrait = PlayerTouchControls(viewModel: model, onDismiss: {}, tintColor: .white)
        let landscape = PlayerTouchControls(viewModel: model, onDismiss: {}, tintColor: .white, isLandscape: true)

        #expect(!portrait.mediaOptions.contains(.quality))
        #expect(!landscape.mediaOptions.contains(.quality))

        model.activePlaybackSource = try JSONDecoder().decode(PlaybackMediaSource.self, from: Data(#"""
        {"Id":"sd","MediaStreams":[{"Index":0,"Type":"Video","Width":640,"Height":480,"BitRate":3000000}]}
        """#.utf8))
        #expect(model.supportsQualityChoice)
        #expect(model.pickerQualities == [.original, .mbps2])
        #expect(model.qualityPickerHint(.original, showsPlaybackStatus: false) == "480p")
        #expect(portrait.mediaOptions.contains(.quality))
        #expect(landscape.mediaOptions == portrait.mediaOptions)

        model.preferences.playerControls.setVisible(false, .quality, in: .transport)
        #expect(!portrait.mediaOptions.contains(.quality))
        #expect(!landscape.mediaOptions.contains(.quality))
    }

    @Test("Music recognition moves into More only for portrait video")
    func mobileMusicRecognitionPlacement() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = try fixture.makeSession().model
        let portrait = PlayerTouchControls(viewModel: model, onDismiss: {}, tintColor: .white)
        let landscape = PlayerTouchControls(viewModel: model, onDismiss: {}, tintColor: .white, isLandscape: true)

        #expect(!portrait.moreOptions.contains(.musicRecognition))
        model.preferences.playerControls.setVisible(true, .musicRecognition, in: .transport)
        #expect(portrait.moreOptions.filter { $0 == .musicRecognition }.count == 1)
        #expect(!landscape.mediaOptions.contains(.musicRecognition))
        #expect(landscape.moreOptions.isEmpty)

        model.isPlayingPreroll = true
        #expect(!portrait.moreOptions.contains(.musicRecognition))
        let live = try fixture.makeSession(live: true).model
        live.preferences.playerControls.setVisible(true, .musicRecognition, in: .transport)
        let liveControls = PlayerTouchControls(viewModel: live, onDismiss: {}, tintColor: .white)
        #expect(!liveControls.moreOptions.contains(.musicRecognition))
    }

    @Test("Portrait puts enabled stream diagnostics in More")
    func mobileDiagnosticsPlacement() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = try fixture.makeSession().model
        let portrait = PlayerTouchControls(viewModel: model, onDismiss: {}, tintColor: .white)
        let landscape = PlayerTouchControls(viewModel: model, onDismiss: {}, tintColor: .white, isLandscape: true)

        model.preferences.playerControls.setVisible(true, .stats, in: .transport)
        #expect(portrait.moreOptions.contains(.stats))
        #expect(landscape.moreOptions.isEmpty)

        model.preferences.playerControls.setVisible(false, .stats, in: .transport)
        #expect(!portrait.moreOptions.contains(.stats))
    }

    @Test("Continue Watching restores the profile and plays the local copy without a widget or detail page")
    func commandResumesLocalCopy() async throws {
        let fixture = try WidgetRefreshFixture(mode: "local-resume")
        defer { fixture.clean() }
        fixture.access.clear()
        let app = fixture.app, dependencies = fixture.dependencies
        let previous = IntentBridge.appState
        IntentBridge.appState = app
        do {
            defer { IntentBridge.appState = previous }
            _ = try await ContinueWatchingIntent().perform()
        }
        try fixture.signIn()
        let request = try #require(app.pendingSharedTitle)
        let result = try await request.resumePlayback(app: app, dependencies: dependencies,
                                                     revision: dependencies.sessionRegistry.participantsRevision)
        let launch = try #require(result)
        app.completeDeepLink(request.id)
        #expect(app.pendingDeepLink == nil && !fixture.access.hasBinding)
        #expect(launch.item.id == "movie" && launch.item.userData?.playbackPositionTicks == 20_000_000)
        dependencies.downloadStore.activate(app.profileKey)
        try #require(dependencies.downloadStore.item(launch.item.id) == nil)
        defer { try? dependencies.downloadStore.delete(itemID: launch.item.id) }
        try await checkDirectResume(launch, app: app, dependencies: dependencies)
    }

    @Test("A direct resume plays the exact file and returns to the original page", arguments: ["Movie", "Episode"])
    func directResumeSkipsDetail(type: String) async throws {
        let suite = "DirectResume.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let dependencies = DependencyContainer(keychainService: InMemoryKeychain(), defaults: defaults)
        let app = AppState()
        let server = JellyfinServer(id: UUID().uuidString, name: "Test", url: try #require(URL(string: "https://example.invalid")), version: "12")
        let store = dependencies.downloadStore
        defer {
            try? store.deleteServer(serverID: server.id)
            defaults.removePersistentDomain(forName: suite)
        }
        dependencies.appState = app
        dependencies.sessionRegistry.apply(active: (server, "viewer"), secondaries: [], baseURL: { $0.url })
        app.setAuthenticated(server: server, user: JellyfinUser(id: "viewer", name: "Test", serverID: server.id,
                                                               hasPassword: false, primaryImageTag: nil, policy: nil))
        app.isLoading = false
        store.activate(app.profileKey)
        let episode = type == "Episode" ? #","SeriesId":"series","IndexNumber":2,"ParentIndexNumber":1"# : ""
        let item = try JSONDecoder().decode(JellyfinItem.self, from: Data(
            #"{"Id":"sample","Type":"\#(type)","Name":"Title","RunTimeTicks":80000000\#(episode)}"#.utf8))
            .stamped(serverID: server.id)
        let launch = try #require(HomeResumeLaunch(item, fromBeginning: false, appState: app, dependencies: dependencies))
        try await checkDirectResume(launch, app: app, dependencies: dependencies)
    }

    private func checkDirectResume(_ launch: HomeResumeLaunch, app: AppState, dependencies: DependencyContainer) async throws {
        let item = launch.item, store = dependencies.downloadStore
        let sample = try #require(Bundle.main.url(forResource: "FirstRunAction", withExtension: "mp4"))
        var manifest = DownloadManifest(itemID: item.id, seriesID: item.seriesId, seasonID: nil, quality: .original,
                                        route: .original, mediaSourceID: "known-source", audioStreamIndex: nil,
                                        playSessionID: nil, state: .complete, createdAt: .now)
        manifest.mediaFileName = "media.mp4"
        manifest.progress.positionTicks = 20_000_000
        let copy = try store.create(manifest, snapshot: DownloadSnapshot(item: item, series: nil, season: nil,
                                                                        source: Self.loadingSource()))
        try FileManager.default.copyItem(at: sample, to: #require(copy.mediaURL))
        let page = Color.black.homeResumePlayer(launch)
            .environment(\.appState, app).environment(\.dependencies, dependencies)
        let host = UIHostingController(rootView: page)
        let navigation = UINavigationController(rootViewController: host)
        let fixture = try Fixture(root: navigation)
        defer { fixture.cleanUp() }

        for _ in 0..<300 {
            if coordinator.activePlayer?.viewModel.hasStartedPlaying == true && !launch.pending { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let player = try #require(coordinator.activePlayer)
        #expect(!launch.pending)
        #expect(player.viewModel.item.id == item.id && player.viewModel.item.type == item.type)
        #expect(player.viewModel.isLocalSession)
        #expect(player.viewModel.hasStartedPlaying)
        #expect(player.viewModel.resumePositionTicks == 20_000_000)
        #expect(navigation.viewControllers.count == 1 && navigation.topViewController === host)
        #expect(navigation.presentedViewController == nil)
        coordinator.minimize(player)
        #expect(fixture.sourceWindow.isKeyWindow)
        coordinator.expand(player)
        #expect(coordinator.activePlayer === player)
        coordinator.close()
        host.rootView = page
        try await Task.sleep(for: .milliseconds(160))
        #expect(!coordinator.hasActiveSession && fixture.sourceWindow.isKeyWindow)
        #expect(navigation.topViewController === host && navigation.presentedViewController == nil)
    }

    @Test("A superseded or revoked resume cannot open while a cover closes", arguments: [false, true])
    func staleDirectResumeCannotLaunch(revoke: Bool) async throws {
        let fixture = try Fixture()
        let suite = "CancelledResume.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            fixture.cleanUp()
            defaults.removePersistentDomain(forName: suite)
        }
        let dependencies = DependencyContainer(keychainService: InMemoryKeychain(), defaults: defaults)
        let app = AppState()
        let server = JellyfinServer(id: "source", name: "Test", url: try #require(URL(string: "https://example.invalid")), version: "12")
        dependencies.sessionRegistry.apply(active: (server, "viewer"), secondaries: [], baseURL: { $0.url })
        app.setAuthenticated(server: server, user: JellyfinUser(id: "viewer", name: "Test", serverID: server.id,
                                                               hasPassword: false, primaryImageTag: nil, policy: nil))
        var allowed = true
        let item = try JSONDecoder().decode(JellyfinItem.self, from: Data(#"{"Id":"id","Type":"Movie","Name":"Title"}"#.utf8))
        let request = try #require(HomeResumeLaunch(item, fromBeginning: false, appState: app,
                                                   dependencies: dependencies, authorized: { allowed }))
        let root = try #require(fixture.sourceWindow.rootViewController)
        let launcher = PlayerLauncherHostVC()
        root.addChild(launcher)
        root.view.addSubview(launcher.view)
        launcher.didMove(toParent: root)
        let cover = UIViewController()
        await withCheckedContinuation { done in
            root.present(cover, animated: false) { done.resume() }
        }
        #expect(root.presentedViewController === cover)
        root.dismiss(animated: true)
        var builds = 0
        launcher.isLaunching = true
        launcher.presentWhenContextIsFree(directResume: request.confirm) {
            builds += 1
            return UIViewController()
        }
        if revoke { allowed = false }
        else { app.requestPlayerDismissal += 1 }
        for _ in 0..<200 {
            if !launcher.isLaunching || builds != 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(builds == 0 && !launcher.isLaunching && !request.pending)
        #expect(launcher.presentedPlayer == nil && root.presentedViewController == nil)
    }

    @Test("Home autoplay mounts its detail page after the navigation transition")
    func homePlaybackAfterNavigation() async throws {
        let navigation = UINavigationController(rootViewController: UIViewController())
        let fixture = try Fixture(root: navigation)
        defer { fixture.cleanUp() }

        var appearedDuringPush: Bool?
        let destination = HomePlaybackDestination { [weak navigation] in
            Color.clear.onAppear {
                appearedDuringPush = navigation?.transitionCoordinator != nil
            }
        }
        navigation.pushViewController(UIHostingController(rootView: destination), animated: true)
        for _ in 0..<100 {
            if appearedDuringPush != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(appearedDuringPush == false)
    }

    @Test("The play button follows the video when its bounds rotate before the window")
    func controlsFollowVideoBounds() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.makeSession()
        let root = try #require(fixture.sourceWindow.rootViewController)
        let host = session.host
        session.model.isLoading = false
        session.model.showControls = true
        root.addChild(host)
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
        defer {
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }

        let overlay = try #require(host.overlayHostingView)
        // Keep the window fixed to model UIKit delivering a new player size first.
        // Outside the button, the gesture view should still receive picture taps.
        for size in [CGSize(width: 844, height: 390), CGSize(width: 390, height: 844),
                     CGSize(width: 760, height: 375)] {
            host.view.frame = CGRect(origin: .zero, size: size)
            host.view.layoutIfNeeded()
            await Task.yield()
            overlay.layoutIfNeeded()
            #expect(overlay.frame == host.view.bounds)
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let button = try #require(overlay.hitTest(center, with: nil))
            #expect(!(button is PlayerGestureCatcher.GestureView))
            let picture = CGPoint(x: center.x + 70, y: center.y)
            #expect(overlay.hitTest(picture, with: nil) is PlayerGestureCatcher.GestureView)
        }
    }

    @Test("A standalone host attempts PlaybackInfo once across repeated placement changes")
    func standaloneDoesNotLaunchAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.makeSession(mode: .standalone)
        coordinator.present(session.host, in: fixture.scene)
        // The mock throws before engine.load(), so this exercises real beginPlayback lifecycle
        // without decoding, server access or test media. Bound the wait for the initial Task.
        for _ in 0..<100 {
            if session.service.playbackInfoRequests > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await session.model.loadTask?.value
        #expect(session.service.playbackInfoRequests == 1)
        let generation = session.model.sessionGeneration
        for _ in 0..<3 {
            coordinator.minimize(session.host)
            coordinator.expand(session.host)
            await Task.yield()
        }
        #expect(session.service.playbackInfoRequests == 1)
        #expect(session.model.sessionGeneration == generation)
        #expect(coordinator.activePlayer === session.host)
        #expect(session.host.viewModel === session.model)
        #expect(session.host.viewModel.player === session.engine)
        #expect(!session.model.didStopPlayback)
    }

    @Test("Closing a loading fullscreen player drops a late server response")
    func closeDuringLoading() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.makeSession(mode: .standalone, holdsPlaybackInfo: true)
        let response = PlaybackInfoResponse(mediaSources: [try Self.loadingSource()], playSessionId: "late")
        coordinator.present(session.host, in: fixture.scene)
        try await session.service.waitForPlaybackInfo()
        let task = try #require(session.model.loadTask)

        #expect(session.model.isLoading)
        #expect(session.model.showControls)
        coordinator.minimize(session.host)
        coordinator.expand(session.host)
        #expect(session.model.showControls)
        session.host.closeMobilePlayer()
        #expect(coordinator.activePlayer == nil)
        #expect(session.model.didStopPlayback)

        session.service.answerPlaybackInfo(at: 0, with: response)
        await task.value
        #expect(session.model.playSessionID == nil)
        #expect(session.model.activePlaybackSource == nil)
        #expect(session.model.errorMessage == nil)
        #expect(session.engine.state == .idle)
    }

    @Test("Full-screen exit keeps the video mounted until the page is revealed and ignores a second close")
    func animatedExit() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.makeSession()
        coordinator.present(session.host, in: fixture.scene)
        session.model.hasStartedPlaying = true
        session.model.isLoading = false
        let viewport = try #require(session.host.view.superview)
        let playerWindow = try #require(viewport.window)
        session.host.closeMobilePlayer()
        session.host.closeMobilePlayer()
        #expect(coordinator.presentation.isEnded)
        #expect(PlayerModalPresence.isPlayerActive)
        #expect(!session.model.didStopPlayback)
        #expect(session.host.overlayHostingView?.alpha == 0)
        if !UIAccessibility.isReduceMotionEnabled {
            #expect(viewport.transform.ty == playerWindow.bounds.height)
        }
        for _ in 0..<100 where coordinator.owns(session.host) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!PlayerModalPresence.isPlayerActive)
        #expect(session.model.didStopPlayback)
        #expect(playerWindow.isHidden)
        #expect(fixture.sourceWindow.isKeyWindow)
        #expect(fixture.sourceWindow.rootViewController?.presentedViewController == nil)
    }

    @Test("A new player replaces an exiting player without waiting for its animation")
    func replacementDuringAnimatedExit() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let first = try fixture.makeSession()
        let second = try fixture.makeSession(id: "replacement")
        coordinator.present(first.host, in: fixture.scene)
        first.model.hasStartedPlaying = true
        first.host.closeMobilePlayer()
        #expect(coordinator.owns(first.host))
        coordinator.present(second.host, in: fixture.scene)
        #expect(first.model.didStopPlayback)
        try await Task.sleep(for: .milliseconds(500))
        #expect(coordinator.owns(second.host))
        #expect(!coordinator.presentation.isEnded)
        #expect(!second.model.didStopPlayback)
        #expect(second.host.view.window?.isKeyWindow == true)
    }

    @Test("Bitrate and audio changes while PlaybackInfo is pending keep the latest selection")
    func mediaOptionsDuringLoading() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.makeSession(mode: .standalone, holdsPlaybackInfo: true, withSource: true)
        let model = session.model
        let source = try Self.loadingSource()
        coordinator.present(session.host, in: fixture.scene)
        try await session.service.waitForPlaybackInfo()
        let first = try #require(model.loadTask)

        #expect(model.isLoading && model.showControls)
        #expect(model.pickerQualities.contains(.mbps2))
        #expect(model.mobileSourceAudioTracks.map(\.index) == [3, 5])
        model.selectMobileSubtitleTrack(id: 7)
        model.selectMobileSpeed(index: 4)
        model.selectMobileSourceAudioTrack(id: 5)
        try await session.service.waitForPlaybackInfo(count: 2)
        let second = try #require(model.loadTask)
        #expect(session.service.playbackInfo(at: 1)?.sourceID == "known-source")
        #expect(session.service.playbackInfo(at: 1)?.audioIndex == 5)

        model.selectStreamingQuality(.mbps2)
        try await session.service.waitForPlaybackInfo(count: 3)
        let third = try #require(model.loadTask)
        #expect(session.service.playbackInfo(at: 2)?.bitrate == StreamingQuality.mbps2.maxStreamingBitrate)
        #expect(session.service.playbackInfo(at: 2)?.sourceID == "known-source")
        #expect(session.service.playbackInfo(at: 2)?.audioIndex == 5)
        #expect(model.mobileSubtitleIndex == 7)
        #expect(model.activeSpeedIndex == 4)

        session.service.answerPlaybackInfo(at: 1, with: .init(mediaSources: [source], playSessionId: "superseded"))
        session.service.answerPlaybackInfo(at: 0, with: .init(mediaSources: [source], playSessionId: "initial"))
        await first.value
        await second.value
        #expect(model.playSessionID == nil)
        #expect(model.isLoading && model.showControls)
        #expect(model.errorMessage == nil)

        // The fixture supplies no media URL. The latest response must still reach source resolution.
        session.service.answerPlaybackInfo(at: 2, with: .init(mediaSources: [source], playSessionId: "latest"))
        await third.value
        #expect(model.playSessionID == "latest")
        #expect(model.activePlaybackSource?.id == source.id)
        #expect(model.effectiveStreamingQuality == .mbps2)
        #expect(model.mobileSourceAudioIndex == 5)
    }

    @Test("A running transcode exposes the source dubs and switches the exact stream at the current position")
    func transcodeAudioSelection() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.makeSession(mode: .standalone, holdsPlaybackInfo: true)
        let model = session.model
        let json = #"""
        {"Id":"rendition","Bitrate":8000000,"DefaultAudioStreamIndex":3,
         "TranscodingUrl":"/master.m3u8?audioStreamIndex=5","MediaStreams":[
          {"Index":0,"Type":"Video","Width":1920,"Height":1080},
          {"Index":1,"Type":"Subtitle","IsExternal":true},
          {"Index":3,"Type":"Audio","Language":"rus","Codec":"aac","Channels":2,"IsDefault":true,"Title":"Студия А · Дубляж"},
          {"Index":5,"Type":"Audio","Language":"rus","Codec":"aac","Channels":2,"DisplayTitle":"Russian - Студия Б (MVO)"},
          {"Index":6,"Type":"Audio","IsExternal":true}
        ]}
        """#
        let source = try JSONDecoder().decode(PlaybackMediaSource.self, from: Data(json.utf8))
        model.activePlaybackSource = source
        model.mediaSourceID = source.id
        model.isLoading = false
        model.hasStartedPlaying = true
        model.activeAudioIndex = 0
        model.activePlayMethod = .directPlay
        let direct = try #require(model.mobileAudioStream(engineID: 4))
        let track = TrackSelectionMatcher.audioTrackInfo(direct, in: source.mediaStreams ?? [])
        #expect(TrackDisplayFormatter.audioPickerLabel(for: track, stream: direct).title.contains("Студия Б (MVO)"))
        model.activePlayMethod = .transcode
        model.streamingQuality = .mbps2
        model.activeSubtitleIndex = 7
        model.activeSpeedIndex = 4
        model.playbackTime = 37
        #expect(!model.preparesMobileTracks)
        #expect(model.mobileSourceAudioTracks.map(\.index) == [3, 5])
        #expect(model.mobileSourceAudioIndex == 5)
        let first = try #require(model.mobileSourceAudioTracks.first)
        #expect(TrackDisplayFormatter.pickerLabel(for: first).title.contains("Студия А · Дубляж"))
        model.selectMobileSourceAudioTrack(id: 5)
        model.selectMobileSourceAudioTrack(id: 6)
        #expect(session.service.playbackInfoRequests == 0)
        model.selectMobileSourceAudioTrack(id: 3)
        try await session.service.waitForPlaybackInfo()
        let task = try #require(model.loadTask)
        #expect(session.service.playbackInfo(at: 0)?.sourceID == source.id)
        #expect(session.service.playbackInfo(at: 0)?.audioIndex == 3)
        #expect(session.service.playbackInfo(at: 0)?.bitrate == StreamingQuality.mbps2.maxStreamingBitrate)
        #expect(model.resumeOverrideSeconds == 37)
        #expect(model.pendingSessionCarry?.speedIndex == 4)
        #expect(model.pendingSessionCarry?.subtitleStreamIndex == 7)
        #expect(model.mobileSourceAudioIndex == 3)
        session.service.cancelPlaybackInfo()
        await task.value
    }

    @Test("A reduced rendition only borrows tracks from its own file version")
    func audioListRespectsSourceVersion() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let model = try fixture.makeSession(withSource: true).model
        model.activePlayMethod = .transcode
        model.hasStartedPlaying = true
        model.isLoading = false
        for id in ["known-source", "another-version"] {
            let json = #"""
            {"Id":"\#(id)","DefaultAudioStreamIndex":5,"MediaStreams":[
               {"Type":"Audio","Index":5,"Language":"deu"}
            ]}
            """#
            model.activePlaybackSource = try JSONDecoder().decode(PlaybackMediaSource.self, from: Data(json.utf8))
            #expect(model.mobileSourceAudioIndex == 5)
            #expect(model.mobileSourceAudioTracks.map(\.index) == (id == "known-source" ? [3, 5] : [5]))
        }
    }

    private static let loadingSourceJSON = #"""
    {"Id":"known-source","Container":"mp4","Bitrate":8000000,"SupportsDirectPlay":true,"MediaStreams":[
      {"Index":0,"Type":"Video","Width":1920,"Height":1080},
      {"Index":3,"Type":"Audio","Language":"eng","Codec":"aac","Channels":2,"IsDefault":true},
      {"Index":5,"Type":"Audio","Language":"deu","Codec":"aac","Channels":2},
      {"Index":7,"Type":"Subtitle","Language":"eng","Codec":"srt"}
    ]}
    """#

    private static func loadingSource() throws -> PlaybackMediaSource {
        try JSONDecoder().decode(PlaybackMediaSource.self, from: Data(loadingSourceJSON.utf8))
    }

    @Test("Minimize and expand retain the exact host, model and engine without loading media")
    func placementKeepsSessionIdentity() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.makeSession()
        coordinator.present(session.host, in: fixture.scene)
        let parent = try #require(session.host.parent)
        let overlay = try #require(session.host.view.window)
        #expect(fixture.sourceWindow.accessibilityElementsHidden)

        coordinator.minimize(session.host)
        #expect(coordinator.presentation.mode == .mini)
        #expect(coordinator.activePlayer === session.host)
        #expect(session.host.viewModel === session.model)
        #expect(session.host.viewModel.player === session.engine)
        #expect(session.host.parent === parent)
        #expect(session.host.view.window === overlay)
        #expect(!session.model.didStopPlayback)
        #expect(fixture.sourceWindow.isKeyWindow)
        #expect(!fixture.sourceWindow.accessibilityElementsHidden)

        coordinator.expand(session.host)
        await Task.yield()
        #expect(coordinator.presentation.mode == .fullscreen)
        #expect(coordinator.activePlayer === session.host)
        #expect(session.host.parent === parent)
        #expect(session.host.view.window === overlay)
        #expect(overlay.isKeyWindow)
        #expect(fixture.sourceWindow.accessibilityElementsHidden)
        #expect(session.model.loadTask == nil)
        #expect(session.service.playbackInfoRequests == 0)
        #expect(session.engine.state == .idle)
    }

    @Test("PiP restoration keeps existing placement and transport", arguments: [false, true])
    func restoreKeepsExistingPlacement(mini: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.makeSession()
        coordinator.present(session.host, in: fixture.scene)
        if mini { coordinator.minimize(session.host) }
        let parent = session.host.parent
        let overlay = session.host.view.window
        let state = session.engine.state
        let position = session.engine.currentTime

        coordinator.pipWillStart(session.host)
        coordinator.pipDidStart(session.host)
        var answers: [Bool] = []
        coordinator.restore(session.host) { answers.append($0) }
        #expect(answers == [true])
        #expect(coordinator.presentation.mode == (mini ? .mini : .fullscreen))
        #expect(session.host.parent === parent)
        #expect(session.host.view.window === overlay)
        #expect(session.host.viewModel === session.model)
        #expect(session.host.viewModel.player === session.engine)

        coordinator.pipDidStop(session.host)
        await Task.yield()
        #expect(answers == [true])
        #expect(!session.host.pipActive)
        #expect(!session.engine.pictureInPictureActive)
        #expect(session.engine.state == state)
        #expect(session.engine.currentTime == position)
        #expect(!session.model.isPlaying)
        #expect(session.model.loadTask == nil)
        #expect(session.service.playbackInfoRequests == 0)
        #expect(!session.model.didStopPlayback)
    }

    @Test("Callbacks from a replaced controller cannot alter the new mini-player")
    func staleCallbacksDoNotTouchReplacement() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let old = try fixture.makeSession(id: "old")
        coordinator.present(old.host, in: fixture.scene)
        coordinator.pipWillStart(old.host)
        coordinator.pipDidStart(old.host)

        let replacement = try fixture.makeSession(id: "replacement")
        coordinator.present(replacement.host, in: fixture.scene)
        coordinator.minimize(replacement.host)
        let before = coordinator.presentation
        let parent = replacement.host.parent

        coordinator.pipWillStart(old.host)
        coordinator.pipDidStart(old.host)
        coordinator.minimize(old.host)
        coordinator.expand(old.host)
        var answers: [Bool] = []
        coordinator.restore(old.host) { answers.append($0) }
        coordinator.pipDidStop(old.host)
        coordinator.pipDidStop(old.host, failed: true)
        coordinator.willClose(old.host)
        coordinator.didClose(old.host)

        #expect(answers == [false])
        #expect(coordinator.activePlayer === replacement.host)
        #expect(coordinator.presentation == before)
        #expect(replacement.host.parent === parent)
        #expect(!replacement.model.didStopPlayback)
        #expect(!replacement.host.pipActive)
        #expect(!replacement.engine.pictureInPictureActive)
        #expect(replacement.service.playbackInfoRequests == 0)
    }

    @Test("Terminal teardown rejects restoration before and after releasing the host")
    func terminalRestoreDoesNotReopen() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.makeSession()
        coordinator.present(session.host, in: fixture.scene)
        coordinator.minimize(session.host)
        coordinator.pipWillStart(session.host)
        coordinator.pipDidStart(session.host)
        coordinator.willClose(session.host)

        var answers: [Bool] = []
        coordinator.restore(session.host) { answers.append($0) }
        #expect(answers == [false])
        #expect(coordinator.presentation.isEnded)
        coordinator.close()
        #expect(!coordinator.hasActiveSession)
        #expect(session.host.parent == nil)
        #expect(session.host.view.window == nil)
        #expect(fixture.sourceWindow.isKeyWindow)
        coordinator.restore(session.host) { answers.append($0) }
        coordinator.pipDidStart(session.host)
        coordinator.pipDidStop(session.host)
        #expect(answers == [false, false])
        #expect(!coordinator.hasActiveSession)
        #expect(session.service.playbackInfoRequests == 0)
    }

    @Test("Mini-player passes outside touches to the source window and fullscreen close restores key")
    func keyWindowAndHitTesting() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.makeSession()
        coordinator.present(session.host, in: fixture.scene)
        let overlay = try #require(session.host.view.window)
        #expect(overlay.isKeyWindow)
        #expect(!fixture.sourceWindow.isKeyWindow)

        coordinator.minimize(session.host)
        let outside = CGPoint(x: overlay.bounds.midX, y: overlay.safeAreaInsets.top + 8)
        let card = session.host.view.convert(session.host.view.bounds, to: overlay)
        #expect(!card.contains(outside))
        #expect(overlay.hitTest(outside, with: nil) == nil)
        #expect(fixture.sourceWindow.hitTest(outside, with: nil) != nil)
        #expect(overlay.hitTest(CGPoint(x: card.midX, y: card.midY), with: nil) != nil)
        #expect(fixture.sourceWindow.isKeyWindow)

        coordinator.expand(session.host)
        #expect(overlay.isKeyWindow)
        coordinator.close()
        #expect(fixture.sourceWindow.isKeyWindow)
        #expect(overlay.isHidden)
        #expect(overlay.rootViewController == nil)
        #expect(!coordinator.hasActiveSession)
    }

    @Test("Free mini-player placement is retained without snapping to a corner")
    func geometryKeepsFreePlacement() {
        let area = CGRect(x: 12, y: 30, width: 1000, height: 700)
        let free = CGRect(x: 135, y: 171, width: 240, height: 135)
        let placed = MobileMiniPlayerGeometry.frame(free, in: area)
        #expect(placed == free)

        let moved = free.offsetBy(dx: 127, dy: 83)
        let afterDrag = MobileMiniPlayerGeometry.frame(moved, in: area)
        #expect(afterDrag == moved)
        #expect(afterDrag.minX != area.minX)
        #expect(afterDrag.maxX != area.maxX)

        let viewportBounds = CGRect(origin: .zero, size: free.size)
        #expect(MobileMiniPlayerGeometry.isButton(CGPoint(x: 28, y: 107), in: viewportBounds))
        #expect(MobileMiniPlayerGeometry.isButton(CGPoint(x: 212, y: 107), in: viewportBounds))
        #expect(!MobileMiniPlayerGeometry.isButton(CGPoint(x: 120, y: 107), in: viewportBounds))
        #expect(!MobileMiniPlayerGeometry.isButton(CGPoint(x: 120, y: 35), in: viewportBounds))
    }

    @Test("Pinch preserves its anchor and clamps size and position across available areas")
    func geometryConstrainsScaling() {
        let area = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let original = CGRect(x: 200, y: 200, width: 240, height: 135)
        let anchor = CGPoint(x: 245, y: 230)
        let resized = MobileMiniPlayerGeometry.scaled(original, by: 1.5, anchor: anchor, in: area)
        #expect(abs(resized.width - 360) < 0.000001)
        #expect(abs((anchor.x - original.minX) / original.width
                    - (anchor.x - resized.minX) / resized.width) < 0.000001)
        #expect(abs((anchor.y - original.minY) / original.height
                    - (anchor.y - resized.minY) / resized.height) < 0.000001)

        let areas = [area, CGRect(x: 20, y: 40, width: 300, height: 500),
                     CGRect(x: 8, y: 10, width: 96, height: 44)]
        for available in areas {
            for scale in [CGFloat(0.01), 1, 20] {
                let frame = MobileMiniPlayerGeometry.scaled(original, by: scale,
                    anchor: CGPoint(x: -400, y: 1500), in: available)
                let maximum = min(640, available.width, available.height * 16 / 9)
                #expect(frame.width <= maximum + 0.000001)
                #expect(frame.width >= min(160, maximum) - 0.000001)
                #expect(abs(frame.width / frame.height - 16 / 9) < 0.000001)
                #expect(frame.minX >= available.minX - 0.000001)
                #expect(frame.maxX <= available.maxX + 0.000001)
                #expect(frame.minY >= available.minY - 0.000001)
                #expect(frame.maxY <= available.maxY + 0.000001)
            }
        }
        let noArea = MobileMiniPlayerGeometry.frame(original, in: .zero)
        #expect(noArea == .zero)
    }

    @Test("Rotation clamps the saved mini-player rectangle while preserving its aspect")
    func geometrySurvivesRotation() {
        let landscape = CGRect(x: 12, y: 12, width: 1000, height: 400)
        let portrait = CGRect(x: 12, y: 40, width: 280, height: 700)
        let original = MobileMiniPlayerGeometry.frame(
            CGRect(x: 600, y: 160, width: 320, height: 180), in: landscape)
        let rotated = MobileMiniPlayerGeometry.frame(original, in: portrait)
        #expect(abs(rotated.width - 280) < 0.000001)
        #expect(portrait.contains(rotated))
        #expect(abs(rotated.width / rotated.height - 16 / 9) < 0.000001)
        let returned = MobileMiniPlayerGeometry.frame(rotated, in: landscape)
        #expect(returned == rotated)
    }

    @Test("Mini-player uses display aspect, adapts corners and retains its relative placement")
    func adaptiveMiniGeometry() throws {
        typealias Geometry = MobileMiniPlayerGeometry
        #expect(Geometry.aspect(for: .zero) == nil)
        #expect(Geometry.aspect(for: CGSize(width: CGFloat.infinity, height: 720)) == nil)
        let area = CGRect(x: 12, y: 65, width: 900, height: 750)
        let narrow = CGRect(x: 20, y: 20, width: 270, height: 300)
        for video in [CGSize(width: 720, height: 540), CGSize(width: 1080, height: 1920),
                      CGSize(width: 2390, height: 1000), CGSize(width: 1024, height: 576),
                      CGSize(width: 800, height: 800)] {
            let ratio = try #require(Geometry.aspect(for: video))
            let start = Geometry.frame(nil, in: area, aspect: ratio)
            let small = Geometry.scaled(start, by: 0.1, anchor: .zero, in: area)
            let large = Geometry.scaled(start, by: 8, anchor: .zero, in: area)
            #expect(Geometry.cornerRadius(for: small.size) < Geometry.cornerRadius(for: large.size))
            let placement = Geometry.Placement(start, in: area)
            let compact = placement.frame(in: narrow, aspect: ratio)
            #expect(abs(compact.maxX - narrow.maxX) < 0.001)
            #expect(placement.frame(in: area, aspect: ratio) == start)
            for frame in [start, small, large, compact] {
                #expect(abs(frame.width / frame.height - ratio) < 0.0001)
                #expect(frame.width >= 100)
                #expect(frame.height >= 72)
            }
        }
        let video = CGRect(x: 0, y: 90, width: 240, height: 135)
        let moved = Geometry.scaled(video, by: 1.5, anchor: CGPoint(x: 200, y: 100),
                                    in: area, translation: CGPoint(x: 140, y: 0))
        #expect(abs(moved.minX - 40) < 0.001)
    }

    @Test("iPad has a larger minimum video size, subject to the available space")
    func minimumVideoSizeByDevice() {
        typealias Geometry = MobileMiniPlayerGeometry
        let area = CGRect(x: 12, y: 40, width: 800, height: 900)
        let video = CGRect(x: 250, y: 320, width: 320, height: 180)
        let center = CGPoint(x: video.midX, y: video.midY)
        let phone = Geometry.scaled(video, by: 0.1, anchor: center, in: area, isPad: false)
        let pad = Geometry.scaled(video, by: 0.1, anchor: center, in: area, isPad: true)
        #expect(phone.size == CGSize(width: 160, height: 90))
        #expect(pad.size == CGSize(width: 224, height: 126))
        #expect(Geometry.frame(phone, in: area, isPad: true) == pad)
        let portrait = Geometry.frame(phone, in: area, aspect: 9 / 16, isPad: true)
        #expect(portrait.width == 160)
        #expect(abs(portrait.width / portrait.height - 9 / 16) < 0.0001)
        let wide = Geometry.frame(phone, in: area, aspect: 2.4, isPad: true)
        #expect(abs(wide.height - 96) < 0.0001)

        var saved = Geometry.Placement(video, in: area)
        let compact = CGRect(x: 12, y: 40, width: 180, height: 260)
        saved.moveHandle(to: compact.midY, in: compact)
        let constrained = saved.frame(in: compact, aspect: 16 / 9, isPad: true)
        #expect(compact.contains(constrained) && constrained.width == compact.width)
        let restored = saved.frame(in: area, aspect: 16 / 9, isPad: true)
        #expect(restored.midY == area.midY && restored.size == video.size)
        let right = Geometry.Placement(constrained, in: compact, edge: .right)
        #expect(right.frame(in: area, aspect: 16 / 9, isPad: true).maxX == area.maxX)
    }

    @Test("A flick decelerates to a bounded stop and only a deliberate side pull hides the picture")
    func inertiaAndEdgeIntent() throws {
        typealias Geometry = MobileMiniPlayerGeometry
        let area = CGRect(x: 0, y: 0, width: 620, height: 460)
        let card = CGRect(x: 180, y: 80, width: 240, height: 135)
        #expect(Geometry.Glide(start: card, velocity: CGPoint(x: 45, y: 30)) == nil)
        let flick = CGPoint(x: 1300, y: 0)
        let glide = try #require(Geometry.Glide(start: card, velocity: flick))
        let middle = glide.frame(after: Geometry.Glide.duration / 2, in: area)
        let end = glide.frame(after: Geometry.Glide.duration, in: area)
        #expect(end.minX > middle.minX && middle.minX > card.minX)
        #expect(middle.minX - card.minX > end.minX - middle.minX)
        #expect(end == glide.frame(after: 10, in: area))
        #expect(end.minY == card.minY)
        #expect(end.maxX < area.maxX)
        let delta = CGPoint(x: 110, y: 20)
        let edge = card.offsetBy(dx: 200, dy: 0)
        let limited = try #require(Geometry.Glide(start: edge, velocity: flick))
        #expect(limited.frame(after: 1, in: area) == edge)
        #expect(Geometry.hidingEdge(card, in: area, translation: delta, velocity: flick) == nil)
        #expect(Geometry.hidingEdge(edge, in: area, translation: delta, velocity: .zero) == nil)
        #expect(Geometry.hidingEdge(edge, in: area, translation: delta, velocity: flick) == .right)
        let beyond = card.offsetBy(dx: -275, dy: 0)
        #expect(Geometry.hidingEdge(beyond, in: area, translation: CGPoint(x: -160, y: 0), velocity: .zero) == .left)
        #expect(Geometry.hidingEdge(beyond, in: area, translation: CGPoint(x: -55, y: 120), velocity: .zero) == nil)
    }

    @Test("A moved tab keeps its height across PiP and a failed start and reopens the video there",
          arguments: [false, true])
    func hiddenMiniReturnsAtSameEdge(left: Bool) throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.makeSession()
        coordinator.present(session.host, in: fixture.scene)
        coordinator.minimize(session.host)
        let container = try #require(session.host.parent as? MobilePlayerContainer)
        let window = try #require(session.host.view.window)
        let viewport = try #require(session.host.view.superview)
        let frame = viewport.frame
        let dx = window.bounds.width * (left ? -1 : 1)
        container.releaseMini(frame.offsetBy(dx: dx, dy: 0), translation: CGPoint(x: dx, y: 0), velocity: .zero)
        let handle = try #require(container.view.subviews.compactMap { $0 as? UIButton }.first)
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        #expect(handle.bounds.size == (isPad ? CGSize(width: 52, height: 76) : CGSize(width: 44, height: 64)))
        let before = handle.center
        let dy = window.bounds.midY - before.y
        let drift: CGFloat = left ? 56 : -56
        container.dragHandle(.began, translation: .zero, velocity: .zero)
        container.dragHandle(.changed, translation: CGPoint(x: 2, y: dy), velocity: .zero)
        #expect(viewport.center == handle.center)
        container.dragHandle(.ended, translation: CGPoint(x: drift, y: dy),
                             velocity: CGPoint(x: drift * 12, y: 0))
        let center = handle.center
        #expect(center.x == before.x && abs(center.y - window.bounds.midY) < 0.001)
        #expect(window.hitTest(before, with: nil) == nil)
        #expect((center.x < window.bounds.midX) == left)
        #expect(handle.alpha == 1)
        #expect(viewport.accessibilityElementsHidden)
        #expect(handle.frame.contains(viewport.frame))
        #expect(viewport.bounds.size == frame.size)
        #expect(window.hitTest(center, with: nil) != nil)
        #expect(window.hitTest(CGPoint(x: frame.midX, y: frame.midY), with: nil) == nil)
        #expect(!window.isKeyWindow)
        for failure in [true, false] {
            coordinator.pipWillStart(session.host)
            if !failure {
                coordinator.pipDidStart(session.host)
                coordinator.restore(session.host) { ready in #expect(ready) }
                #expect(handle.frame.contains(viewport.frame))
            }
            coordinator.pipDidStop(session.host, failed: failure)
            #expect(coordinator.presentation.mode == .mini)
            #expect(handle.center == center && handle.alpha == 1)
            #expect(handle.frame.contains(viewport.frame))
            #expect(viewport.bounds.size == frame.size)
        }
        handle.sendActions(for: .primaryActionTriggered)
        #expect(handle.alpha == 0)
        #expect(viewport.isUserInteractionEnabled)
        #expect(!viewport.accessibilityElementsHidden)
        #expect(viewport.transform.isIdentity)
        #expect(window.bounds.contains(viewport.frame))
        #expect(viewport.frame.size == frame.size)
        #expect(abs(viewport.frame.midY - center.y) < 0.001)
        #expect(coordinator.presentation.mode == .mini)
        #expect(session.service.playbackInfoRequests == 0)
        #expect(session.host.view.window === window)
        coordinator.expand(session.host)
        #expect(viewport.frame == window.bounds)
    }

    @Test("The tab reaches both ends and an inward pull opens the whole picture inside the safe area")
    func pullMovedTab() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.makeSession()
        coordinator.present(session.host, in: fixture.scene)
        UIView.performWithoutAnimation { coordinator.minimize(session.host) }
        let container = try #require(session.host.parent as? MobilePlayerContainer)
        let viewport = try #require(session.host.view.superview)
        let area = container.view.safeAreaLayoutGuide.layoutFrame.insetBy(dx: 12, dy: 12)
        let original = viewport.frame
        let dx = area.width
        container.releaseMini(original.offsetBy(dx: dx, dy: 0), translation: CGPoint(x: dx, y: 0), velocity: .zero)
        let handle = try #require(container.view.subviews.compactMap { $0 as? UIButton }.first)
        for dy in [-area.height, area.height] {
            let delta = CGPoint(x: 0, y: dy)
            container.dragHandle(.began, translation: delta, velocity: .zero)
            container.dragHandle(.ended, translation: delta, velocity: .zero)
            container.prepareForInlinePlayback()
            #expect(dy < 0 ? handle.frame.minY == area.minY : handle.frame.maxY == area.maxY)
            #expect(handle.frame.contains(viewport.frame))
        }
        let inward = CGPoint(x: -60, y: 1)
        container.dragHandle(.began, translation: inward, velocity: .zero)
        container.finishMiniInteraction()
        container.dragHandle(.ended, translation: inward, velocity: .zero)
        #expect(handle.alpha == 1 && handle.frame.contains(viewport.frame))
        container.dragHandle(.began, translation: inward, velocity: .zero)
        container.dragHandle(.ended, translation: inward, velocity: .zero)
        #expect(handle.alpha == 0 && viewport.transform.isIdentity)
        #expect(viewport.frame.size == original.size)
        #expect(viewport.frame.maxY == area.maxY && viewport.frame.maxX == area.maxX)
        #expect(coordinator.presentation.mode == .mini)
        #expect(session.service.playbackInfoRequests == 0)
    }

    @Test("Local video keeps its clock, decode source and pause across mini, edge and PiP callbacks",
          arguments: [PlaybackBackend.native, .software])
    func playingMiniKeepsSource(backend: PlaybackBackend) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.makeSession()
        let engine = session.engine
        let sample = try #require(Bundle.main.url(forResource: "FirstRunAction", withExtension: "mp4"))
        coordinator.present(session.host, in: fixture.scene)
        coordinator.minimize(session.host)
        // A simulator can route even H.264 to software. Use the engine's direct AVPlayer
        // route with the local URL to exercise both renderers without a server or a global override.
        var options = LoadOptions(autoplay: false)
        options.nativeRemoteHLS = backend == .native
        options.preferredDecodePath = backend == .software ? .software : .automatic
        _ = try await engine.load(url: sample, options: options)
        let generation = session.model.sessionGeneration
        let source = engine.currentAVPlayer
        let software = engine.softwarePiPSource
        #expect(engine.playbackBackend == backend)
        #expect((source != nil) == (backend == .native))
        #expect((software != nil) == (backend == .software))
        let viewport = try #require(session.host.view.superview)
        let container = try #require(session.host.parent as? MobilePlayerContainer)
        engine.play()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while engine.currentTime < 0.15 && .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let start = engine.currentTime
        #expect(start > 0)
        let video = session.model.videoSize
        #expect(session.host.player === source)
        #expect(abs(viewport.bounds.width / viewport.bounds.height - video.width / video.height) < 0.001)
        let dx = container.view.bounds.width
        container.releaseMini(viewport.frame.offsetBy(dx: dx, dy: 0), translation: CGPoint(x: dx, y: 0), velocity: .zero)
        let handle = try #require(container.view.subviews.compactMap { $0 as? UIButton }.first)
        let playingDeadline = ContinuousClock.now.advanced(by: .seconds(3))
        while engine.currentTime <= start && .now < playingDeadline { try await Task.sleep(for: .milliseconds(20)) }
        if let software {
            // The playback clock can keep running while an offscreen display layer stalls.
            // Compare rendered frames once the hide animation has completed.
            func frames() async -> Int? {
                await withCheckedContinuation { result in
                    software.layer.sampleBufferRenderer.loadVideoPerformanceMetrics { metrics in
                        result.resume(returning: metrics.map { $0.totalNumberOfFrames - $0.numberOfDroppedFrames })
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(500))
            let first = await frames()
            try await Task.sleep(for: .milliseconds(700))
            if let first, let last = await frames() {
                #expect(last > first)
                print("[MiniPlayback] rendered frames while hidden=\(last - first)")
            }
        }
        #expect(engine.currentTime > start)
        #expect(engine.state == .playing)
        coordinator.pipWillStart(session.host)
        coordinator.pipDidStart(session.host)
        coordinator.restore(session.host) { ready in #expect(ready) }
        coordinator.pipDidStop(session.host)
        #expect(handle.alpha == 1)
        handle.sendActions(for: .primaryActionTriggered)
        #expect(engine.state == .playing)
        engine.pause()
        let paused = engine.currentTime
        coordinator.expand(session.host)
        coordinator.minimize(session.host)
        coordinator.pipWillStart(session.host)
        coordinator.pipDidStart(session.host)
        coordinator.sceneDidBecomeActive()
        coordinator.pipDidStop(session.host)
        #expect(engine.state == .paused)
        #expect(abs(engine.currentTime - paused) < 0.05)
        #expect(engine.currentAVPlayer === source)
        #expect(engine.softwarePiPSource === software)
        #expect(session.model.sessionGeneration == generation)
        #expect(session.service.playbackInfoRequests == 0)
        print("[MiniPlayback] backend=\(engine.playbackBackend) size=\(video) start=\(start) paused=\(paused) last=\(engine.currentTime) systemPiP=\(AVPictureInPictureController.isPictureInPictureSupported())")
    }

    @Test("Late portrait metadata reshapes an already minimized video and its mask")
    func portraitVideoArrivesInMini() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.makeSession()
        coordinator.present(session.host, in: fixture.scene)
        coordinator.minimize(session.host)
        let viewport = try #require(session.host.view.superview)
        let initialRadius = viewport.layer.cornerRadius
        let url = try #require(Bundle.main.url(forResource: "MediaflowSplashiPadPortrait", withExtension: "mp4"))
        var options = LoadOptions(autoplay: false)
        options.nativeRemoteHLS = true
        _ = try await session.engine.load(url: url, options: options)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while viewport.bounds.width >= viewport.bounds.height && .now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let size = session.model.videoSize
        #expect(size.width > 0 && size.height > size.width)
        #expect(abs(viewport.bounds.width / viewport.bounds.height - size.width / size.height) < 0.001)
        #expect(viewport.layer.cornerRadius != initialRadius)
        #expect((viewport.layer.mask as? CAShapeLayer)?.path?.boundingBox == viewport.bounds)
        #expect(session.service.playbackInfoRequests == 0)
    }

    @Test("An interrupted glide cannot move a returned or expanded video")
    func interruptGlideOnPiP() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.makeSession()
        coordinator.present(session.host, in: fixture.scene)
        UIView.performWithoutAnimation { coordinator.minimize(session.host) }
        let container = try #require(session.host.parent as? MobilePlayerContainer)
        let viewport = try #require(session.host.view.superview)
        let start = viewport.frame
        container.releaseMini(start, translation: .zero, velocity: CGPoint(x: 0, y: -1100))
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        if !UIAccessibility.isReduceMotionEnabled {
            while viewport.frame.minY >= start.minY && .now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(viewport.frame.minY < start.minY)
        }
        coordinator.pipWillStart(session.host)
        let stopped = viewport.frame
        coordinator.pipDidStart(session.host)
        coordinator.sceneDidBecomeActive()
        coordinator.pipDidStop(session.host)
        try await Task.sleep(for: .milliseconds(380))
        #expect(viewport.frame == stopped)
        #expect(viewport.frame.size == start.size)
        container.releaseMini(stopped, translation: .zero, velocity: CGPoint(x: 0, y: -1000))
        coordinator.expand(session.host)
        try await Task.sleep(for: .milliseconds(360))
        #expect(viewport.frame == container.view.bounds)
        #expect(session.service.playbackInfoRequests == 0)
    }

    @Test("The app-owned viewport masks mini-player corners and owns its gesture recognizers")
    func viewportClipsVideoAndArbitratesGestures() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let session = try fixture.makeSession()
        coordinator.present(session.host, in: fixture.scene)
        let viewport = try #require(session.host.view.superview)
        let gestures = viewport.gestureRecognizers ?? []
        let pan = try #require(gestures.compactMap { $0 as? UIPanGestureRecognizer }.first)
        let pinch = try #require(gestures.compactMap { $0 as? UIPinchGestureRecognizer }.first)
        let tap = try #require(gestures.compactMap { $0 as? UITapGestureRecognizer }.first)
        #expect(gestures.count == 3)
        #expect(gestures.allSatisfy { !$0.isEnabled })
        #expect(viewport.layer.mask == nil)
        #expect(pan.maximumNumberOfTouches == 1)
        #expect(tap.numberOfTapsRequired == 1)
        #expect(tap.numberOfTouchesRequired == 1)
        #expect(pan.delegate != nil)
        #expect(pinch.delegate != nil)
        #expect(tap.delegate != nil)

        coordinator.minimize(session.host)
        let mask = try #require(viewport.layer.mask as? CAShapeLayer)
        let path = try #require(mask.path)
        let gesturesEnabled = gestures.allSatisfy { $0.isEnabled }
        #expect(gesturesEnabled)
        #expect(viewport.layer.masksToBounds)
        #expect(viewport.layer.cornerCurve == .continuous)
        #expect(viewport.layer.cornerRadius == MobileMiniPlayerGeometry.cornerRadius(for: viewport.bounds.size))
        #expect(path.boundingBox == viewport.bounds)
        #expect(!path.contains(CGPoint(x: viewport.bounds.minX + 0.5, y: viewport.bounds.minY + 0.5)))
        #expect(path.contains(CGPoint(x: viewport.bounds.midX, y: viewport.bounds.minY + 0.5)))
        #expect(session.host.view.frame == viewport.bounds)

        coordinator.expand(session.host)
        #expect(viewport.layer.mask == nil)
        #expect(!viewport.layer.masksToBounds)
        #expect(gestures.allSatisfy { !$0.isEnabled })
        #expect(session.host.view.superview === viewport)
        #expect(coordinator.activePlayer === session.host)
        #expect(session.host.viewModel === session.model)
        #expect(session.host.viewModel.player === session.engine)
        #expect(session.service.playbackInfoRequests == 0)
    }

    @Test("Ordinary foreground return stops native PiP and retains the existing mini-player")
    func activationReturnsPictureToMiniPlayer() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try #require(fixture.scene.activationState == .foregroundActive)
        let session = try fixture.makeSession()
        coordinator.present(session.host, in: fixture.scene)
        coordinator.minimize(session.host)
        let viewport = try #require(session.host.view.superview)
        let mask = try #require(viewport.layer.mask as? CAShapeLayer)
        let roundedPath = try #require(mask.path)
        let frame = viewport.frame
        let state = session.engine.state
        let position = session.engine.currentTime
        #expect(session.host.allowsPictureInPicturePlayback)

        coordinator.pipWillStart(session.host)
        coordinator.pipDidStart(session.host)
        // Merely starting PiP while the scene is foreground must not immediately stop it.
        #expect(session.host.allowsPictureInPicturePlayback)

        // A pending layer animation can still present square corners with a rounded model path.
        let maskAnimation = CABasicAnimation(keyPath: #keyPath(CAShapeLayer.path))
        maskAnimation.fromValue = CGPath(rect: viewport.bounds, transform: nil)
        maskAnimation.toValue = roundedPath
        maskAnimation.duration = 1
        mask.add(maskAnimation, forKey: #keyPath(CAShapeLayer.path))
        let cornerAnimation = CABasicAnimation(keyPath: #keyPath(CALayer.cornerRadius))
        cornerAnimation.fromValue = 0
        cornerAnimation.toValue = MobileMiniPlayerGeometry.cornerRadius(for: viewport.bounds.size)
        cornerAnimation.duration = 1
        viewport.layer.add(cornerAnimation, forKey: #keyPath(CALayer.cornerRadius))

        coordinator.sceneDidBecomeActive()
        #expect(!session.host.allowsPictureInPicturePlayback)
        #expect(viewport.layer.mask === mask)
        #expect(mask.animationKeys()?.isEmpty ?? true)
        #expect(viewport.layer.animation(forKey: #keyPath(CALayer.cornerRadius)) == nil)
        #expect(mask.path?.boundingBox == viewport.bounds)
        #expect(mask.path?.contains(CGPoint(x: 0.5, y: 0.5)) == false)
        let receivingFrame = session.host.view.frame
        #expect(receivingFrame.width < viewport.bounds.width)
        for x in [receivingFrame.minX, receivingFrame.maxX] {
            for y in [receivingFrame.minY, receivingFrame.maxY] {
                #expect(mask.path?.contains(CGPoint(x: x, y: y)) == true)
            }
        }
        #expect(coordinator.presentation.mode == .mini)
        #expect(viewport.frame == frame)
        #expect(session.host.view.superview === viewport)
        #expect(coordinator.activePlayer === session.host)
        coordinator.sceneDidBecomeActive()
        #expect(!session.host.allowsPictureInPicturePlayback)
        #expect(session.host.view.frame == receivingFrame)

        coordinator.pipDidStop(session.host)
        #expect(session.host.allowsPictureInPicturePlayback)
        #expect(session.host.canStartPictureInPictureAutomaticallyFromInline)
        #expect(coordinator.presentation.pipPhase == .inactive)
        #expect(coordinator.presentation.mode == .mini)
        #expect(viewport.frame == frame)
        #expect(session.host.view.frame == viewport.bounds)
        #expect(session.engine.state == state)
        #expect(session.engine.currentTime == position)
        #expect(session.model.loadTask == nil)
        #expect(session.service.playbackInfoRequests == 0)
        #expect(!session.model.didStopPlayback)
    }

    @Test("Foreground activation during PiP startup waits for didStart before requesting inline return")
    func activationRacingPiPStartReturnsAfterStart() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try #require(fixture.scene.activationState == .foregroundActive)
        let session = try fixture.makeSession()
        coordinator.present(session.host, in: fixture.scene)
        coordinator.minimize(session.host)
        let viewport = try #require(session.host.view.superview)
        let frame = viewport.frame
        coordinator.pipWillStart(session.host)
        coordinator.sceneDidBecomeActive()
        #expect(session.host.allowsPictureInPicturePlayback)
        #expect(coordinator.presentation.pipPhase == .starting)
        coordinator.pipDidStart(session.host)
        #expect(!session.host.allowsPictureInPicturePlayback)
        #expect(coordinator.presentation.mode == .mini)
        #expect(viewport.frame == frame)
        coordinator.pipDidStop(session.host)
        #expect(session.host.allowsPictureInPicturePlayback)
        #expect(session.service.playbackInfoRequests == 0)
        #expect(session.model.loadTask == nil)
    }

    @Test("Foreground notifications after session close cannot reopen a player")
    func activationAfterCloseDoesNotReopen() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try #require(fixture.scene.activationState == .foregroundActive)
        let session = try fixture.makeSession()
        coordinator.present(session.host, in: fixture.scene)
        coordinator.minimize(session.host)
        coordinator.pipWillStart(session.host)
        coordinator.pipDidStart(session.host)
        coordinator.close()
        coordinator.sceneDidBecomeActive()
        coordinator.pipDidStart(session.host)
        coordinator.pipDidStop(session.host)
        #expect(!coordinator.hasActiveSession)
        #expect(coordinator.presentation.isEnded)
        #expect(session.host.parent == nil)
        #expect(session.host.view.window == nil)
        #expect(session.model.didStopPlayback)
        #expect(session.service.playbackInfoRequests == 0)
        #expect(fixture.sourceWindow.isKeyWindow)
    }

    @MainActor
    private final class Fixture {
        let scene: UIWindowScene
        let sourceWindow: UIWindow
        private weak var priorKeyWindow: UIWindow?
        private let defaultsName = "MobilePlayerCoordinatorTests.\(UUID().uuidString)"
        private var sessions: [Session] = []

        init(root: UIViewController = UIViewController()) throws {
            MobilePlayerCoordinator.shared.close()
            scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.session.role == .windowApplication })
            priorKeyWindow = scene.windows.first(where: \.isKeyWindow)
            sourceWindow = UIWindow(windowScene: scene)
            sourceWindow.rootViewController = root
            sourceWindow.rootViewController?.view.backgroundColor = .black
            sourceWindow.makeKeyAndVisible()
            sourceWindow.layoutIfNeeded()
        }

        func makeSession(id: String = "movie", mode: PlayerPresentationMode = .continuing,
                         holdsPlaybackInfo: Bool = false, withSource: Bool = false, live: Bool = false) throws -> Session {
            let defaults = try #require(UserDefaults(suiteName: defaultsName))
            let service = NoPlaybackService(holdsPlaybackInfo: holdsPlaybackInfo)
            let engine = try AetherEngine()
            let source = withSource ? ",\"MediaSources\":[\(loadingSourceJSON)]" : ""
            let item = try JSONDecoder().decode(JellyfinItem.self,
                from: Data("{\"Id\":\"\(id)\",\"Name\":\"Test\",\"Type\":\"Movie\",\"RunTimeTicks\":1000000000\(source)}".utf8))
            let model = PlayerViewModel(item: item, startFromBeginning: false,
                playbackService: service, userID: "test", preferences: PlaybackPreferences(store: defaults),
                isLiveSession: live, engine: engine)
            let host = PlayerHostController(viewModel: model, theme: .default, mode: mode,
                onDismiss: {})
            let session = Session(host: host, model: model, engine: engine, service: service)
            sessions.append(session)
            return session
        }

        func cleanUp() {
            MobilePlayerCoordinator.shared.close()
            for session in sessions where !session.model.didStopPlayback { session.model.stopPlayback() }
            for session in sessions { session.service.cancelPlaybackInfo() }
            sourceWindow.isHidden = true
            sourceWindow.rootViewController = nil
            priorKeyWindow?.makeKey()
            UserDefaults.standard.removePersistentDomain(forName: defaultsName)
        }
    }

    private struct Session {
        let host: PlayerHostController
        let model: PlayerViewModel
        let engine: AetherEngine
        let service: NoPlaybackService
    }

    private final class NoPlaybackService: JellyfinPlaybackServiceProtocol, @unchecked Sendable {
        struct PlaybackRequest {
            let bitrate: Int?
            let sourceID: String?
            let audioIndex: Int?
        }

        private let lock = NSLock()
        private let holdsPlaybackInfo: Bool
        private var requests: [PlaybackRequest] = []
        private var pending: [Int: CheckedContinuation<PlaybackInfoResponse, Error>] = [:]
        var baseURL: URL? { nil }
        var deviceID: String { "mobile-tests" }
        var playbackInfoRequests: Int { lock.withLock { requests.count } }
        struct UnexpectedPlaybackRequest: Error {}

        init(holdsPlaybackInfo: Bool) { self.holdsPlaybackInfo = holdsPlaybackInfo }

        func getPlaybackInfo(itemID: String, userID: String, profile: [String: Any]?) async throws -> PlaybackInfoResponse {
            try await getPlaybackInfo(itemID: itemID, userID: userID, profile: profile, mediaSourceID: nil, audioStreamIndex: nil)
        }

        func getPlaybackInfo(itemID: String, userID: String, profile: [String: Any]?,
                             mediaSourceID: String?, audioStreamIndex: Int?) async throws -> PlaybackInfoResponse {
            let request = PlaybackRequest(bitrate: profile?["MaxStreamingBitrate"] as? Int,
                                          sourceID: mediaSourceID, audioIndex: audioStreamIndex)
            return try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    let index = requests.count
                    requests.append(request)
                    if holdsPlaybackInfo { pending[index] = continuation }
                    else { continuation.resume(throwing: UnexpectedPlaybackRequest()) }
                }
            }
        }

        func playbackInfo(at index: Int) -> PlaybackRequest? {
            lock.withLock { requests.indices.contains(index) ? requests[index] : nil }
        }

        func waitForPlaybackInfo(count: Int = 1) async throws {
            for _ in 0..<100 {
                if playbackInfoRequests >= count { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(playbackInfoRequests >= count)
        }

        func answerPlaybackInfo(at index: Int, with response: PlaybackInfoResponse) {
            lock.withLock { pending.removeValue(forKey: index) }?.resume(returning: response)
        }

        func cancelPlaybackInfo() {
            lock.withLock {
                for continuation in pending.values { continuation.resume(throwing: CancellationError()) }
                pending.removeAll()
            }
        }
        func getLivePlaybackInfo(itemID: String, userID: String, profile: [String: Any]?, maxStreamingBitrate: Int,
                                 enableDirectPlay: Bool, autoOpenLiveStream: Bool) async throws -> PlaybackInfoResponse {
            lock.withLock {
                requests.append(PlaybackRequest(bitrate: maxStreamingBitrate, sourceID: nil, audioIndex: nil))
            }
            throw UnexpectedPlaybackRequest()
        }
        func reportPlaybackStart(_ report: PlaybackStartReport) async throws {}
        func reportPlaybackProgress(_ report: PlaybackProgressReport) async throws {}
        func reportPlaybackStopped(_ report: PlaybackStopReport) async throws {}
        func closeLiveStream(liveStreamID: String) async throws {}
        func stopActiveEncodings(playSessionID: String) async throws {}
        func getSessions() async throws -> [JellyfinSessionInfo] { [] }
        func getSeasons(seriesID: String, userID: String) async throws -> [JellyfinItem] { [] }
        func getEpisodes(seriesID: String, seasonID: String, userID: String) async throws -> [JellyfinItem] { [] }
        func getEpisodeSegments(itemID: String) async throws -> EpisodeSegments { throw UnexpectedPlaybackRequest() }
        func buildStreamURL(itemID: String, mediaSourceID: String, container: String?, isStatic: Bool) -> URL? { nil }
        func buildSubtitleURL(itemID: String, mediaSourceID: String, streamIndex: Int, format: String) -> URL? { nil }
        func buildChapterImageURL(itemID: String, chapterIndex: Int, imageTag: String, maxWidth: Int) -> URL? { nil }
        func buildTrickplayTileURL(itemID: String, width: Int, tileIndex: Int) -> URL? { nil }
        func searchRemoteSubtitles(itemID: String, language: String) async throws -> [RemoteSubtitleInfo] { [] }
        func downloadRemoteSubtitle(itemID: String, subtitleID: String) async throws {}
        func deleteSubtitle(itemID: String, index: Int) async throws {}
        func buildTranscodeURL(relativePath: String) -> URL? { nil }
        func buildLiveStreamFileURL(sourcePath: String) -> URL? { nil }
    }
}
