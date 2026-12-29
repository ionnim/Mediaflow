import Testing
import Foundation
import AetherEngine
@testable import Mediaflow

/// The state machine behind "the server is gone", i.e. the difference between a stall the engine will
/// still recover from and one that no amount of reconnecting can fix. The probing timer around it is a
/// thin shell (`SourceOutageWatchdog`); everything that decides anything lives here.
///
/// Probe results go through a local `let` before every `#expect`: the macro captures its argument
/// expression into a non-mutating closure, so calling a `mutating` member inside one does not compile.
struct SourceOutageTrackerTests {

    @Test func idleTrackerAsksForNoProbes() {
        let tracker = SourceOutageTracker()
        #expect(!tracker.wantsProbe)
    }

    @Test func stallArmsProbing() {
        var tracker = SourceOutageTracker()
        tracker.setStalled(true)
        #expect(tracker.wantsProbe)
    }

    @Test func aServerThatAnswersClearsTheStreak() {
        var tracker = SourceOutageTracker()
        tracker.setStalled(true)
        let first = tracker.recordProbe(succeeded: false)
        let second = tracker.recordProbe(succeeded: false)
        let third = tracker.recordProbe(succeeded: true)
        #expect(!first)
        #expect(!second)
        #expect(!third)
        #expect(tracker.failures == 0)
    }

    @Test func threeFailuresInARowCallTheOutage() {
        var tracker = SourceOutageTracker()
        tracker.setStalled(true)
        let first = tracker.recordProbe(succeeded: false)
        let second = tracker.recordProbe(succeeded: false)
        let third = tracker.recordProbe(succeeded: false)
        #expect(!first)
        #expect(!second)
        #expect(third)
    }

    /// The verdict fires once per stall. Without the latch a watchdog whose owner ignores the first call
    /// would re-enter the error path on every following probe.
    @Test func verdictIsReportedOnce() {
        var tracker = SourceOutageTracker()
        tracker.setStalled(true)
        for _ in 0..<(SourceOutageTracker.failuresBeforeVerdict - 1) {
            _ = tracker.recordProbe(succeeded: false)
        }
        let verdict = tracker.recordProbe(succeeded: false)
        let again = tracker.recordProbe(succeeded: false)
        #expect(verdict)
        #expect(!again)
        #expect(!tracker.wantsProbe, "a called outage stops the probing")
    }

    @Test func leavingTheStallAxisDisarmsAndClearsTheStreak() {
        var tracker = SourceOutageTracker()
        tracker.setStalled(true)
        _ = tracker.recordProbe(succeeded: false)
        _ = tracker.recordProbe(succeeded: false)
        tracker.setStalled(false)
        #expect(!tracker.wantsProbe)
        #expect(tracker.failures == 0)
        tracker.setStalled(true)
        let afterRearm = tracker.recordProbe(succeeded: false)
        #expect(!afterRearm, "the streak restarts, it does not resume")
    }

    /// iOS keeps playing audio in the background on purpose (AetherEngine#127 grace). Throwing the user
    /// out of a backgrounded session because the probe could not run would be wrong, so an inactive app
    /// probes not at all.
    @Test func inactiveAppDoesNotProbe() {
        var tracker = SourceOutageTracker()
        tracker.setStalled(true)
        tracker.setActive(false)
        #expect(!tracker.wantsProbe)
        tracker.setActive(true)
        #expect(tracker.wantsProbe)
    }

    /// Coming back to an app that was inactive mid-stall must not inherit a stale streak: the failures
    /// counted before the pause say nothing about the link now.
    @Test func returningToActiveRestartsTheStreak() {
        var tracker = SourceOutageTracker()
        tracker.setStalled(true)
        _ = tracker.recordProbe(succeeded: false)
        _ = tracker.recordProbe(succeeded: false)
        tracker.setActive(false)
        tracker.setActive(true)
        let afterReturn = tracker.recordProbe(succeeded: false)
        #expect(tracker.failures == 1)
        #expect(!afterReturn)
    }

    /// After a retry the same tracker serves the new session, so the latch has to come off with it.
    @Test func resetClearsTheCalledVerdict() {
        var tracker = SourceOutageTracker()
        tracker.setStalled(true)
        for _ in 0..<SourceOutageTracker.failuresBeforeVerdict {
            _ = tracker.recordProbe(succeeded: false)
        }
        tracker.reset()
        #expect(!tracker.wantsProbe)
        #expect(tracker.failures == 0)
        tracker.setStalled(true)
        #expect(tracker.wantsProbe)
    }

    /// A probe result that arrives after the stall ended (the request was already in flight) must not
    /// count: the axis it was asked about is gone.
    @Test func probeResultAfterDisarmIsIgnored() {
        var tracker = SourceOutageTracker()
        tracker.setStalled(true)
        _ = tracker.recordProbe(succeeded: false)
        _ = tracker.recordProbe(succeeded: false)
        tracker.setStalled(false)
        let late = tracker.recordProbe(succeeded: false)
        #expect(!late)
        #expect(tracker.failures == 0)
    }
}

struct VideoOutageTests {
    @Test func holdSoftwareClockOnlyAtTheContiguousFrontier() {
        var outage = VideoOutage()
        #expect(!outage.needsClockHold(position: 16.53, bufferedThrough: 243.55))
        #expect(!outage.needsClockHold(position: 7, bufferedThrough: 0))
        #expect(outage.needsClockHold(position: 29.84, bufferedThrough: 29.95))
        #expect(outage.needsClockHold(position: 30, bufferedThrough: 30))
        outage.itemFailed()
        #expect(!outage.needsClockHold(position: 30.25, bufferedThrough: 30.25))
    }

    @Test func aReaderDisconnectDoesNotInterruptBufferedVideo() {
        var outage = VideoOutage()
        for i in 0...VideoOutage.offlineLimit {
            let result = outage.record(answered: false, position: 7 + Double(i), ahead: 227 - Double(i),
                                       paused: false, buffering: false, segmented: false)
            #expect(result == .wait)
        }
        for i in 0...5 {
            let result = outage.record(answered: true, position: 40 + Double(i), ahead: 0,
                                       paused: false, buffering: true, segmented: true)
            #expect(result == .wait)
        }
    }

    @Test func intentionalPauseDoesNotSpendTheOfflineBudget() {
        var outage = VideoOutage()
        for i in 0...VideoOutage.offlineLimit * 2 {
            let result = outage.record(answered: i > VideoOutage.offlineLimit, position: 7, ahead: 0,
                                       paused: true, buffering: false, segmented: false)
            #expect(result == .wait)
        }
    }

    @Test func depletedBufferAllowsTimeForAutomaticReconnectionThenOffersRetry() {
        var outage = VideoOutage()
        for probe in 1...VideoOutage.offlineLimit {
            let result = outage.record(answered: false, position: 12, ahead: 0, paused: false,
                                       buffering: true, segmented: false)
            #expect(result == (probe == VideoOutage.offlineLimit ? .offerRetry : .wait))
        }
    }

    @Test func stalledVideoReopensOnlyIfTheEngineDoesNotResume() {
        var outage = VideoOutage()
        for i in 0...3 {
            let result = outage.record(answered: i > 0, position: 12, ahead: 0.06, paused: false,
                                       buffering: true, segmented: false)
            #expect(result == (i == 3 ? .reopen : .wait))
        }
    }

    @Test func aPurgedLoopbackSegmentCanStrandAHealthyConnection() {
        let local = VideoOutage.monitorsSegments(route: .loopback, transcode: false)
        #expect(local)
        #expect(!VideoOutage.monitorsSegments(route: .software, transcode: false))
        #expect(VideoOutage.monitorsSegments(route: .remoteBypass, transcode: true))
        var outage = VideoOutage()
        for i in 1...5 {
            let result = outage.record(answered: true, position: 23.91, ahead: 0.09, paused: false,
                                       buffering: true, segmented: local)
            #expect(result == (i == 5 ? .reopen : .wait))
        }
    }

    @Test func expiredPlaylistCanStallEvenWhenAllReadinessProbesSucceed() {
        for segmented in [false, true] {
            var outage = VideoOutage()
            for i in 1...5 {
                let result = outage.record(answered: true, position: 12, ahead: 0, paused: false,
                                           buffering: true, segmented: segmented)
                #expect(result == (i == 5 && segmented ? .reopen : .wait))
            }
        }
    }

    @Test func failedItemWaitsForServerThenReopensEvenWithStaleLoadedRanges() {
        for paused in [true, false] {
            var outage = VideoOutage()
            outage.itemFailed()
            let down = outage.record(answered: false, position: 29, ahead: 13, paused: paused,
                                     buffering: false, segmented: true)
            let up = outage.record(answered: true, position: 29, ahead: 13, paused: paused,
                                   buffering: false, segmented: true)
            #expect(down == .wait)
            #expect(up == .reopen)
        }
    }

    @Test func failureClassificationDoesNotRetryPermanentErrorsOrThrottling() {
        let native = PlaybackErrorInfo(kind: .nativeItemFailed, message: "")
        #expect(VideoOutage.canReopen(native, transcode: true))
        #expect(!VideoOutage.canReopen(native, transcode: false))
        let cert = PlaybackErrorInfo(kind: .nativeItemFailed, message: "", underlyingDomain: NSURLErrorDomain,
                                     underlyingCode: NSURLErrorServerCertificateUntrusted)
        #expect(!VideoOutage.canReopen(cert, transcode: true))
        for kind in [PlaybackErrorKind.sourceRateLimited, .sourceCertificateRejected, .hlsFormatUnsupported] {
            #expect(!VideoOutage.canReopen(PlaybackErrorInfo(kind: kind, message: ""), transcode: true))
        }
        #expect(VideoOutage.canRetryLoad(APIError.httpError(statusCode: 503, data: nil)))
        #expect(!VideoOutage.canRetryLoad(APIError.httpError(statusCode: 429, data: nil)))
        #expect(!VideoOutage.canRetryLoad(APIError.unauthorized(message: nil)))
    }

    @Test func aNewPlaylistMustActuallyPlayBeforeGettingMoreRetries() {
        var attempts = VideoRecoveryAttempts()
        attempts.reopened(at: 35)
        attempts.reopened(at: 35)
        attempts.advanced(to: 35.2)
        #expect(!attempts.canReopen)
        attempts.advanced(to: 51)
        #expect(attempts.canReopen)
        #expect(!attempts.isRecovering)
    }
}
