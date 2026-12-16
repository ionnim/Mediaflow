import AetherEngine
import Foundation
import Testing
@testable import Mediaflow

@MainActor
struct StatsBufferPairTests {
    private let english = Locale(identifier: "en_US")
    private let russian = Locale(identifier: "ru_RU")

    @Test func withoutACacheOnlyTheBufferShows() {
        let text = StatsOverlayView.formatBufferPair(seconds: 45.7, cachedBytes: nil, locale: english)
        #expect(text == "+" + StatsOverlayView.formatCompactBuffer(45.7, locale: english))
    }

    @Test func withACacheBothHalvesShow() {
        let text = StatsOverlayView.formatBufferPair(seconds: 12, cachedBytes: 3 * 1_048_576, locale: english)
        #expect(text.hasPrefix("+12.0"))
        #expect(text.hasSuffix("3 MiB"))
    }

    @Test func aCacheWithoutABufferKeepsItsPlaceholder() {
        let text = StatsOverlayView.formatBufferPair(seconds: nil, cachedBytes: 2 * 1_048_576, locale: english)
        #expect(text.hasPrefix("—  ·  "))
        #expect(text.hasSuffix("2 MiB"))
    }

    @Test func nativeVODUsesTheTransportFrontierEvenWhenAVPlayerStopsFetching() {
        // Paused loopback H.264. The consumer stopped at 31.2 s, disk prefetch continued.
        for end in [168.15, 216.05] {
            let ahead = StatsOverlayView.bufferAhead(route: .loopback, isLive: false, nativeSeconds: 6.824,
                                                     playhead: 24.376, bufferedPosition: end)
            #expect(ahead == end - 24.376)
            let compact = StatsOverlayView.formatCompactBuffer(ahead, locale: russian)
            let full = StatsOverlayView.formatBufferPair(seconds: ahead, cachedBytes: 77_399_171, locale: russian)
            #expect(full.hasPrefix("+" + compact))
        }
    }

    @Test func aSeparateRangeAfterAGapDoesNotExtendHLSBufferOrHistory() {
        #expect(StatsOverlayView.bufferAhead(route: .remoteBypass, isLive: false, nativeSeconds: 36,
                                             playhead: 10, bufferedPosition: 14) == 4)
        let ranges = [0.0...4.0, 12.5...43.0]
        #expect(StatsOverlayView.cachedBehind(playhead: 20, ranges: ranges) == 7.5)
        #expect(StatsOverlayView.cachedBehind(playhead: 11, ranges: ranges) == nil)
        #expect(StatsOverlayView.cachedBehind(playhead: 0, ranges: []) == nil)
    }

    @Test func liveKeepsItsOwnWindowAndSoftwareUsesTheAVFrontier() {
        #expect(StatsOverlayView.bufferAhead(route: .loopback, isLive: true, nativeSeconds: 4.25,
                                             playhead: 10, bufferedPosition: 24) == 4.25)
        #expect(StatsOverlayView.bufferAhead(route: .software, isLive: false, nativeSeconds: nil,
                                             playhead: 10, bufferedPosition: 13.25) == 3.25)
        #expect(StatsOverlayView.bufferAhead(route: .software, isLive: false, nativeSeconds: nil,
                                             playhead: 10, bufferedPosition: 7) == 0)
        #expect(StatsOverlayView.bufferAhead(route: .none, isLive: false, nativeSeconds: nil,
                                             playhead: 10, bufferedPosition: 24) == nil)
        #expect(StatsOverlayView.bufferAhead(route: .loopback, isLive: false, nativeSeconds: nil,
                                             playhead: .nan, bufferedPosition: 24) == nil)
    }

    @Test func compactBufferShowsOneFractionDigitUsingTheViewerLocale() {
        let label = StatsOverlayView.formatCompactBuffer(12.36, locale: russian)
        #expect(label.contains("12,4"))
        #expect(label.hasSuffix("с"))
        #expect(StatsOverlayView.formatCompactBuffer(0, locale: russian).contains("0,0"))
        #expect(StatsOverlayView.formatCompactBuffer(nil, locale: russian) == "—")
    }

    @Test func sourceRateUsesElapsedTimeAndResetsBetweenSessions() {
        var rate = StatsOverlayView.SourceRate()
        rate.sample(bytes: 6_000_000, at: 1)
        #expect(rate.mbps == nil)
        rate.sample(bytes: 9_000_000, at: 2.5)
        #expect(rate.mbps == 16)
        rate.sample(bytes: 9_000_000, at: 3.5)
        #expect(rate.mbps == 0)
        rate.sample(bytes: 300, at: 4.5)
        #expect(rate.mbps == nil)
        rate.sample(bytes: nil, at: 5)
        rate.sample(bytes: 3_000_000, at: 6)
        #expect(rate.mbps == nil)
        rate.sample(bytes: 3_000_200, at: 6)
        #expect(rate.mbps == nil)
    }

    @Test func sourceBytesAndSpeedAreAlwaysFromTheSameLink() {
        for route in [VideoRoute.loopback, .software, .remoteBypass] {
            let transfer = StatsOverlayView.network(route: route, local: false,
                sourceMbps: 0, sourceBytes: 11_310_953, playerMbps: 4376.581, playerBytes: 6_053_387)
            #expect(transfer.mbps == (route == .remoteBypass ? 4376.581 : 0))
            #expect(transfer.transferred == (route == .remoteBypass ? 6_053_387 : 11_310_953))
        }
        let offline = StatsOverlayView.network(route: .loopback, local: true, sourceMbps: 0, sourceBytes: 0,
                                               playerMbps: 4376.581, playerBytes: 6_053_387)
        #expect(offline.mbps == nil && offline.transferred == nil)
    }

    @Test func ratesAreDecimalAndVolumesAreBinaryInBothPresentations() {
        #expect(StatsOverlayView.formatRate(0, locale: russian) == "0,0 Mbps")
        #expect(StatsOverlayView.formatRate(.infinity, locale: english) == "—")
        #expect(StatsOverlayView.formatRate(0.002, locale: russian) == "<0,1 Mbps")
        #expect(StatsOverlayView.formatNetworkPair(mbps: 8.15, transferred: 1_572_864, locale: russian)
                == "8,2 Mbps  ·  1,5 MiB")
        #expect(StatsOverlayView.formatNetworkPair(mbps: nil, transferred: 1 << 30, locale: english)
                == "—  ·  1 GiB")
        #expect(StatsOverlayView.formatByteCount(524_288, locale: english) == "512 KiB")
        #expect(StatsOverlayView.formatByteCount(0, locale: english) == "0 B")
    }
}
