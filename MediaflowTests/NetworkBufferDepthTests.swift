import Testing
import Foundation
@testable import Mediaflow

@MainActor
struct NetworkBufferDepthTests {

    @Test func systemMapsToEngineDefault() {
        #expect(PlaybackPreferences.NetworkBufferDepth.system.forwardBufferSegments == nil)
        #expect(PlaybackPreferences.NetworkBufferDepth.system.transcodeBufferSeconds(duration: 7200) == nil)
    }

    @Test func fixedTranscodeRequestsDoNotDependOnDuration() {
        typealias Depth = PlaybackPreferences.NetworkBufferDepth
        for duration in [0.0, 7200.0] {
            #expect(Depth.oneMinute.transcodeBufferSeconds(duration: duration) == 60)
            #expect(Depth.fiveMinutes.transcodeBufferSeconds(duration: duration) == 300)
            #expect(Depth.maximum.transcodeBufferSeconds(duration: duration) == 300)
        }
    }

    @Test func unlimitedTranscodeUsesTheWholeTitleOnceDurationIsKnown() {
        let depth = PlaybackPreferences.NetworkBufferDepth.unlimited
        for duration in [0.0, -1.0, .nan, .infinity] {
            #expect(depth.transcodeBufferSeconds(duration: duration) == nil)
        }
        for duration in [42.25, 735.0, 7200.0, 14_400.5] {
            #expect(depth.transcodeBufferSeconds(duration: duration) == duration)
        }
    }

    @Test func stagesMapToSegmentCounts() {
        #expect(PlaybackPreferences.NetworkBufferDepth.oneMinute.forwardBufferSegments == 15)
        #expect(PlaybackPreferences.NetworkBufferDepth.fiveMinutes.forwardBufferSegments == 75)
        #expect(PlaybackPreferences.NetworkBufferDepth.maximum.forwardBufferSegments == 150)
    }

    // AE#207: Int.max is the engine's contract for "buffer the entire source"; it clamps to 2700 and
    // bounds the prefetch by the session disk budget instead of the segment count.
    @Test func unlimitedRequestsTheWholeSource() {
        #expect(PlaybackPreferences.NetworkBufferDepth.unlimited.forwardBufferSegments == Int.max)
    }

    // Contract against AetherEngine AE#102/AE#207: forwardWindow clamp is 4...2700, plus Int.max as
    // the explicit whole-source request.
    @Test func allNonNilStagesWithinEngineClamp() {
        for depth in PlaybackPreferences.NetworkBufferDepth.allCases {
            if let seg = depth.forwardBufferSegments {
                #expect(seg >= 4)
                #expect(seg <= 2700 || seg == Int.max)
            }
        }
    }

    // The picker reads allCases, so the order is the user-visible ladder.
    @Test func stagesAreOrderedByDepth() {
        #expect(PlaybackPreferences.NetworkBufferDepth.allCases
            == [.system, .oneMinute, .fiveMinutes, .maximum, .unlimited])
    }

    @Test func titleKeyFollowsConvention() {
        #expect(PlaybackPreferences.NetworkBufferDepth.oneMinute.titleKey == "settings.playback.buffer.oneMinute")
    }

    @Test func defaultsToFiveMinutesButKeepsAnExplicitSystemChoice() {
        let suite = UserDefaults(suiteName: "NetworkBufferDepthTests.default")!
        suite.removePersistentDomain(forName: "NetworkBufferDepthTests.default")
        let prefs = PlaybackPreferences(store: suite)
        #expect(prefs.networkBufferDepth == .fiveMinutes)
        #expect(prefs.networkBufferDepth.forwardBufferSegments == 75)
        #expect(prefs.networkBufferDepth.transcodeBufferSeconds(duration: 7200) == 300)
        prefs.networkBufferDepth = .system
        #expect(PlaybackPreferences(store: suite).networkBufferDepth == .system)
        suite.removePersistentDomain(forName: "NetworkBufferDepthTests.default")
    }

    @Test func persistsAcrossInstances() {
        let suite = UserDefaults(suiteName: "NetworkBufferDepthTests.persist")!
        suite.removePersistentDomain(forName: "NetworkBufferDepthTests.persist")
        let a = PlaybackPreferences(store: suite)
        a.networkBufferDepth = .maximum
        let b = PlaybackPreferences(store: suite)
        #expect(b.networkBufferDepth == .maximum)
    }

    @Test func persistsUnlimitedAcrossInstances() {
        let suite = UserDefaults(suiteName: "NetworkBufferDepthTests.unlimited")!
        suite.removePersistentDomain(forName: "NetworkBufferDepthTests.unlimited")
        let a = PlaybackPreferences(store: suite)
        a.networkBufferDepth = .unlimited
        let b = PlaybackPreferences(store: suite)
        #expect(b.networkBufferDepth == .unlimited)
        #expect(b.networkBufferDepth.transcodeBufferSeconds(duration: 7200) == 7200)
    }
}
