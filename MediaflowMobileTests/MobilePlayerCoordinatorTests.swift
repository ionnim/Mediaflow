import AetherEngine
import AVKit
import Foundation
import QuartzCore
import SwiftUI
import Testing
import UIKit
@testable import Mediaflow

/// Hosted iOS integration tests for ownership and UIKit placement. No media is loaded: `.continuing`
/// uses an existing idle engine; the standalone case throws from mocked PlaybackInfo before load.
/// Actual automatic PiP and frame/audio continuity remain physical-device checks.
@MainActor
@Suite("Mobile player coordinator", .serialized)
struct MobilePlayerCoordinatorTests {
    private let coordinator = MobilePlayerCoordinator.shared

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

    @Test("Home autoplay mounts its detail page after the navigation transition")
    func homePlaybackAfterNavigation() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let navigation = UINavigationController(rootViewController: UIViewController())
        fixture.sourceWindow.rootViewController = navigation
        fixture.sourceWindow.layoutIfNeeded()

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
        #expect(viewport.layer.cornerRadius == 16)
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
        cornerAnimation.toValue = MobileMiniPlayerGeometry.cornerRadius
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

        init() throws {
            MobilePlayerCoordinator.shared.close()
            scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.session.role == .windowApplication })
            priorKeyWindow = scene.windows.first(where: \.isKeyWindow)
            sourceWindow = UIWindow(windowScene: scene)
            sourceWindow.rootViewController = UIViewController()
            sourceWindow.rootViewController?.view.backgroundColor = .black
            sourceWindow.makeKeyAndVisible()
            sourceWindow.layoutIfNeeded()
        }

        func makeSession(id: String = "movie", mode: PlayerPresentationMode = .continuing,
                         holdsPlaybackInfo: Bool = false, withSource: Bool = false) throws -> Session {
            let defaults = try #require(UserDefaults(suiteName: defaultsName))
            let service = NoPlaybackService(holdsPlaybackInfo: holdsPlaybackInfo)
            let engine = try AetherEngine()
            let source = withSource ? ",\"MediaSources\":[\(loadingSourceJSON)]" : ""
            let item = try JSONDecoder().decode(JellyfinItem.self,
                from: Data("{\"Id\":\"\(id)\",\"Name\":\"Test\",\"Type\":\"Movie\",\"RunTimeTicks\":1000000000\(source)}".utf8))
            let model = PlayerViewModel(item: item, startFromBeginning: false,
                playbackService: service, userID: "test", preferences: PlaybackPreferences(store: defaults),
                engine: engine)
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
        func buildAudioStreamURL(itemID: String, mediaSourceID: String, container: String?, isStatic: Bool) -> URL? { nil }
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
