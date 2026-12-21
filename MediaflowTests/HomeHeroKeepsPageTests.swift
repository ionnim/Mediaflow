import Testing
import Foundation
import AVFoundation
@testable import Mediaflow

/// Closing a detail page can refetch Home. In Favorites mode that reshuffled the banner, and any new
/// list sent it to its first page, so the viewer came back to another title with focus on its Play
/// button (measured on the Apple TV, 2026-11-14).
@Suite(.serialized)
struct HomeHeroKeepsPageTests {
    @Test @MainActor func launchWaitsForVisibleArtworkFromTheCurrentFeed() {
        let home = HomeLaunchPreparation()
        let profile = ProfileKey(serverID: "one", userID: "viewer")
        #expect(!home.needsTime(for: profile))
        home.feed = .init(profile: profile, rowsFinished: false, heroIDs: nil)
        #expect(home.needsTime(for: profile))
        #expect(!home.needsTime(for: ProfileKey(serverID: "two", userID: "viewer")))
        home.feed = .init(profile: profile, rowsFinished: true, heroIDs: nil)
        #expect(home.needsTime(for: profile))
        home.feed = .init(profile: profile, rowsFinished: true, heroIDs: ["today"])
        home.preparedHeroIDs = ["yesterday"]
        #expect(home.needsTime(for: profile))
        home.warmingPosters = true
        home.preparedHeroIDs = ["today"]
        #expect(home.needsTime(for: profile))
        home.warmingPosters = false
        #expect(!home.needsTime(for: profile))
    }

    @Test @MainActor func launchSkipsAnEmptyOrDisabledCarouselAndFailedFeed() {
        let home = HomeLaunchPreparation()
        let profile = ProfileKey(serverID: "one", userID: "viewer")
        home.feed = .init(profile: profile, rowsFinished: true, heroIDs: [])
        #expect(!home.needsTime(for: profile))
        home.feed = nil
        home.warmingPosters = true
        #expect(!home.needsTime(for: profile))
    }

    #if os(tvOS)
    @Test @MainActor func detailRevealStartsAtTheExactPreviewCrop() throws {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        for width in [1280.0, 1920.0, 2560.0, 3840.0] {
            let size = CGSize(width: width, height: 1080)
            let crop = HomeHeroTrailerVideoView.autoplayFrame(in: screen, videoSize: size, topInset: 0)
            let transform = try #require(TVHeroTrailerHandoff.previewTransform(in: screen, picture: size, crop: crop))
            let fill = max(screen.width / size.width, screen.height / size.height)
            // CALayer applies the transform around the center of the unzoomed picture.
            let full = CGRect(x: -size.width * fill / 2, y: -size.height * fill / 2,
                              width: size.width * fill, height: size.height * fill)
            let initial = full.applying(transform).offsetBy(dx: screen.midX, dy: screen.midY)
            #expect(abs(initial.minX - crop.minX) < 0.01)
            #expect(abs(initial.minY - crop.minY) < 0.01)
            #expect(abs(initial.width - crop.width) < 0.01)
            #expect(abs(initial.height - crop.height) < 0.01)
        }
        #expect(TVHeroTrailerHandoff.previewTransform(in: screen, picture: .zero, crop: .zero) == nil)
    }
    #endif

    #if os(iOS)
    /// Simulate a cold launch before the full player has configured the shared session.
    /// A player can be unmuted and connected but still inaudible with the Ring/Silent switch on.
    @Test @MainActor func explicitTrailerSoundDoesNotDependOnTheRinger() async throws {
        let session = AVAudioSession.sharedInstance()
        let previous = (session.category, session.mode, session.routeSharingPolicy, session.categoryOptions)
        defer { try? session.setCategory(previous.0, mode: previous.1, policy: previous.2, options: previous.3) }
        try session.setCategory(.soloAmbient, mode: .default)

        let audio = HeroTrailerAudio()
        await SilentAutoplayAudio.prepare(audio.player)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeTestAudio(to: url)
        let item = HomeHeroTrailerStream.previewItem(url: url)
        audio.player.appliesMediaSelectionCriteriaAutomatically = false
        audio.player.replaceCurrentItem(with: item)
        defer {
            audio.setMuted(true)
            audio.player.pause()
            audio.player.replaceCurrentItem(with: nil)
        }
        audio.player.play()
        for _ in 0..<200 where !(audio.player.currentTime().seconds > 0) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(item.status == .readyToPlay)
        #expect(audio.player.isMuted)
        #expect(session.category == .soloAmbient)

        audio.setMuted(false)
        for _ in 0..<200 where audio.player.isMuted {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!audio.player.isMuted)
        #expect(session.category == .playback)
        #expect(audio.player.currentItem === item)
        let start = audio.player.currentTime()
        for _ in 0..<100 where audio.player.currentTime() <= start {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(audio.player.currentTime() > start)
        audio.setMuted(true)
        #expect(audio.player.isMuted)
    }

    private func writeTestAudio(to url: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        let channels = try #require(buffer.floatChannelData)
        buffer.frameLength = buffer.frameCapacity
        for frame in 0..<Int(buffer.frameLength) {
            let sample = 0.001 * sin(2 * Float.pi * Float(frame) / 120)
            channels[0][frame] = sample
            channels[1][frame] = sample
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        for _ in 0..<500 { try file.write(from: buffer) }
    }
    #endif

    #if os(iOS) || os(tvOS)
    @Test @MainActor func onlyTheCurrentPreviewCanOptIntoSound() async throws {
        let audio = HeroTrailerAudio()
        #if os(iOS)
        // An existing media session belongs to its original player.
        let session = AVAudioSession.sharedInstance()
        let previous = (session.category, session.mode, session.routeSharingPolicy, session.categoryOptions)
        defer { try? session.setCategory(previous.0, mode: previous.1, policy: previous.2, options: previous.3) }
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        await SilentAutoplayAudio.prepare(audio.player)
        if #available(iOS 27.0, *) { #expect(audio.player.disconnectedFromSystemAudio) }
        #endif
        #expect(audio.isMuted && audio.player.isMuted)
        audio.setMuted(false)
        for _ in 0..<100 where audio.player.isMuted {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!audio.isMuted && !audio.player.isMuted)
        #if os(iOS)
        #expect(session.mode == .default)
        #expect(session.categoryOptions.contains(.mixWithOthers))
        if #available(iOS 27.0, *) { #expect(!audio.player.disconnectedFromSystemAudio) }
        #endif
        #expect(HeroTrailerAudio().player.isMuted)
        audio.setMuted(true)
        audio.setMuted(false)
        audio.setMuted(true)
        #if os(iOS)
        if #available(iOS 27.0, *) {
            for _ in 0..<100 where !audio.player.disconnectedFromSystemAudio {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(audio.player.disconnectedFromSystemAudio)
        }
        #endif
        #expect(audio.isMuted && audio.player.isMuted)
    }
    #endif

    @Test(arguments: [false, true])
    func trailerPreferenceKeepsAutomaticPaging(showTrailers: Bool) {
        let mode = HomeHeroCarousel.Autoplay(isHeld: false, showTrailers: showTrailers)
        let dwell = mode.posterDwell(hasLocalTrailer: true)
        #expect(mode.posterDwell(hasLocalTrailer: false) == 8)
        #expect(mode.advanceDelay(itemCount: 1, posterRemaining: dwell, trailerFinished: nil) == nil)
        #expect(mode.advanceDelay(itemCount: 2, posterRemaining: dwell - 3, trailerFinished: nil) == dwell - 3)
        if !showTrailers {
            #expect(mode == .posters)
            #expect(dwell == 8)
            // Turning saving on during a trailer removes it without a playback-ended event.
            #expect(mode.advanceDelay(itemCount: 2, posterRemaining: dwell, trailerFinished: false) == 8)
        } else {
            #expect(mode == .trailers)
            #expect(dwell == 12)
            #expect(mode.advanceDelay(itemCount: 2, posterRemaining: dwell, trailerFinished: false) == nil)
            #expect(mode.advanceDelay(itemCount: 2, posterRemaining: dwell, trailerFinished: true) == 0.55)
        }
        let held = HomeHeroCarousel.Autoplay(isHeld: true, showTrailers: showTrailers)
        #expect(held == .paused)
        #expect(held.advanceDelay(itemCount: 2, posterRemaining: 3, trailerFinished: true) == nil)
    }

    private func item(_ id: String) -> JellyfinItem {
        JellyfinItem(seriesStub: id, name: id)
    }

    @Test func aReloadKeepsTheShownPicksInTheirOrder() {
        let shown = ["c", "a", "b"].map(item)
        let reshuffled = ["a", "b", "d", "c"].map(item)

        let picks = HomeViewModel.keepingPicks(shown, from: reshuffled, limit: 8)

        #expect(picks.map(\.id) == ["c", "a", "b", "d"])
    }

    @Test func aRemovedFavouriteDropsOutAndTheLimitHolds() {
        let shown = ["a", "b", "c"].map(item)
        let candidates = ["c", "x", "a", "y", "z"].map(item)

        let picks = HomeViewModel.keepingPicks(shown, from: candidates, limit: 3)

        #expect(picks.map(\.id) == ["a", "c", "x"])
    }

    @Test func theTitleOnScreenKeepsItsPage() {
        #expect(HomeHeroCarousel.pageKeepingTitle(onScreen: 2, of: ["a", "b", "c"], in: ["c", "a", "b"]) == 0)
        #expect(HomeHeroCarousel.pageKeepingTitle(onScreen: 0, of: ["a", "b", "c"], in: ["b", "c", "a"]) == 2)
    }

    @Test func aTitleThatLeftFallsBackToTheFirstPage() {
        #expect(HomeHeroCarousel.pageKeepingTitle(onScreen: 1, of: ["a", "b"], in: ["a", "c"]) == 0)
        #expect(HomeHeroCarousel.pageKeepingTitle(onScreen: 5, of: ["a"], in: ["a"]) == 0)
    }
}
