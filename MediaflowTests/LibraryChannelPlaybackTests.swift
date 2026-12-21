import AetherEngine
import CoreGraphics
import Foundation
import Testing
@testable import Mediaflow
#if canImport(UIKit)
import UIKit
#endif

@MainActor
@Suite(.serialized)
struct LibraryChannelPlaybackTests {
    private final class BundleToken {}

    #if canImport(UIKit)
    @Test func mediaflowChannelSymbolIsAvailableToThePlayer() throws {
        let image = try #require(UIImage(named: "MediaflowSymbol"))
        #expect(image.size.width > 0 && image.size.height > 0)
    }
    #endif

    private func video(_ name: String, seconds: Double = 6) throws -> LibraryChannelVideo {
        let json = #"{"Id":"\#(name)","Name":"\#(name)","Type":"Movie","RunTimeTicks":\#(Int64(seconds * 10_000_000)),"UserData":{"PlaybackPositionTicks":50000000,"Played":false}}"#
        return try #require(LibraryChannelVideo(JSONDecoder().decode(JellyfinItem.self, from: Data(json.utf8))))
    }

    private func makePlayer(_ videos: [LibraryChannelVideo], anchor: Date,
                            service: RecordingPlaybackService, canTranscode: Bool = true) throws -> PlayerViewModel {
        let channel = LibraryChannel(name: "Fixture", order: .guideOrder)
        let schedule = LibraryChannelSchedule(videos: videos, channel: channel, anchor: anchor)
        let prefs = PlaybackPreferences(store: UserDefaults(suiteName: "test.libraryChannel.\(UUID())")!)
        prefs.autoplayNextEpisode = false
        let engine = try AetherEngine()
        return PlayerViewModel(item: videos[0].item, startFromBeginning: false,
                               playbackService: service, userID: "viewer", preferences: prefs,
                               canTranscodeVideo: canTranscode,
                               libraryPlayback: .init(channel: channel, schedule: schedule, logoURL: nil), engine: engine)
    }

    private func fixture() throws -> URL {
        try #require(Bundle(for: BundleToken.self).url(forResource: "preroll-fixture", withExtension: "mp4"))
    }

    private func wait(for condition: () -> Bool, seconds: Double = 15) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            guard ContinuousClock.now < end else {
                Issue.record("Playback did not reach the expected state in \(seconds) seconds")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test func watermarkStaysInsideTheVisiblePictureAndSafeEdges() {
        #if os(tvOS)
        let platformScale: CGFloat = 2.5
        let displayScale: CGFloat = 0.85
        #else
        let platformScale: CGFloat = 1
        let displayScale: CGFloat = 1
        #endif
        let video = CGSize(width: 1920, height: 1080)
        let portrait = CGSize(width: 400, height: 800)
        let fit = LibraryChannelWatermark.logoFrame(videoSize: video, in: portrait, fillsSurface: false)
        #expect(abs(fit.width - 15.2 * platformScale * displayScale) < 0.001)
        #expect(abs(fit.minY - ((portrait.height - 225) / 2 + 16)) < 0.001)
        #expect(fit.maxY < (portrait.height + 225) / 2)
        #expect(abs(fit.maxX - (portrait.width - 16)) < 0.001)

        let fill = LibraryChannelWatermark.logoFrame(videoSize: video, in: portrait, fillsSurface: true,
                                                       topInset: 52, trailingInset: 24)
        #expect(abs(fill.minY - 84) < 0.001)
        #expect(abs(fill.maxX - (portrait.width - 24 - 32)) < 0.001)

        let fourByThree = CGSize(width: 4, height: 3)
        let pillarboxed = LibraryChannelWatermark.logoFrame(videoSize: fourByThree,
                                                              in: video, fillsSurface: false)
        #expect(abs(pillarboxed.width - 36.8 * platformScale * displayScale) < 0.001)
        #expect(abs(pillarboxed.maxX - (video.width - 240 - 32)) < 0.001)

        let nickelodeon = LibraryChannelWatermark.logoFrame(videoSize: fourByThree, in: video,
                                                              fillsSurface: false, isNickelodeon: true)
        #expect(abs(nickelodeon.width - pillarboxed.width * 3.5) < 0.001)
        #expect(abs(nickelodeon.minY - pillarboxed.minY) < 0.001)
        #expect(abs(nickelodeon.maxX - pillarboxed.maxX) < 0.001)

        let small = LibraryChannelWatermark.logoFrame(videoSize: video, in: CGSize(width: 110, height: 60),
                                                         fillsSurface: false, isNickelodeon: true)
        #expect(abs(small.width - 28 * displayScale) < 0.001)
        #expect(abs(small.minY - 16) < 0.001)
        #expect(LibraryChannelWatermark.logoFrame(videoSize: video, in: .zero, fillsSurface: false).isEmpty)
    }

    @Test func sharedETVWaitsForAnAllowedSlotWithoutRequestingRestrictedMedia() async throws {
        let service = RecordingPlaybackService()
        service.streamURLs = ["allowed": try fixture()]
        let unavailable = JellyfinItem(id: LibraryChannelProgram.unavailableID, name: "Передача недоступна", type: .unknown)
        let allowed = try video("allowed").item
        let channel = LibraryChannel(name: "ETV", source: .automatic("10"))
        let engine = try AetherEngine()
        let boundary = Date().addingTimeInterval(2)
        let schedule = LibraryChannelSchedule(broadcasts: [
            .init(item: unavailable, start: boundary.addingTimeInterval(-60), end: boundary),
            .init(item: allowed, start: boundary, end: boundary.addingTimeInterval(6))
        ])
        let vm = PlayerViewModel(item: unavailable, startFromBeginning: false, playbackService: service,
                                 userID: "viewer", preferences: PlaybackPreferences(store: UserDefaults(suiteName: UUID().uuidString)!),
                                 canTranscodeVideo: true, libraryPlayback: .init(channel: channel, schedule: schedule, logoURL: nil),
                                 engine: engine)
        defer { vm.stopPlayback() }
        vm.beginPlayback()
        try await wait { vm.errorTitle == "Передача недоступна" }
        #expect(service.playbackInfoRequests.isEmpty && service.startedReports.isEmpty)
        try await wait { vm.item.id == allowed.id && vm.hasStartedPlaying }
        #expect(vm.libraryChannelProgram?.start == boundary)
        #expect(service.playbackInfoRequests == [allowed.id])
    }

    @Test func showsEachProgrammeInSessionsWithoutUpdatingResume() async throws {
        let service = RecordingPlaybackService()
        let clip = try fixture()
        service.streamURLs = ["A": clip, "B": clip]
        let anchor = Date().addingTimeInterval(-1.5)
        let vm = try makePlayer([video("A"), video("B")], anchor: anchor, service: service)
        defer { vm.stopPlayback() }
        let requestedAt = Date()
        vm.beginPlayback()
        try await wait { vm.item.id == "A" && vm.hasStartedPlaying && vm.playbackTime > 1 }
        try await wait { service.startedReports.count == 1 }
        let openingReport = try #require(service.startedReports.first)
        #expect(openingReport.itemId == nil)
        #expect(openingReport.sessionItem?.id == "A")
        // The channel selects its start before the player buffers, including on an AirPlay route.
        let start = openingReport.positionTicks.ticksToSeconds
        let requestedPosition = requestedAt.timeIntervalSince(anchor)
        #expect((requestedPosition - 0.001...requestedPosition + 1.5).contains(start))
        #expect(vm.playbackTime + 0.3 >= start)
        #expect(!openingReport.canSeek)
        let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(openingReport)) as? [String: Any])
        #expect(encoded["ItemId"] == nil)
        let programme = try #require(encoded["Item"] as? [String: Any])
        #expect(programme["Name"] as? String == "A")
        #expect(programme["Type"] as? String == "Movie")
        #expect(programme["MediaType"] as? String == "Video")
        try await wait { vm.item.id == "B" && vm.hasStartedPlaying && vm.playbackTime > 0 }
        #expect(vm.libraryChannelProgram?.start == anchor.addingTimeInterval(6))
        #expect(service.playbackInfoRequests.prefix(2) == ["A", "B"])
        #expect(service.introRequests.isEmpty)
        await vm.reportProgress()
        vm.stopPlayback()
        try await wait { service.killedEncodings.contains("ps-B") }
        #expect(service.startedReports.compactMap(\.sessionItem?.id) == ["A", "B"])
        #expect(service.checkedInReports.contains { $0.sessionItem?.id == "B" && $0.playSessionId == "ps-B" })
        #expect(service.checkedInReports.allSatisfy { $0.itemId == nil && !$0.canSeek })
        #expect(service.stoppedReports.map(\.playSessionId) == ["ps-A", "ps-B"])
        #expect(service.stoppedReports.allSatisfy { $0.itemId == nil })
        #expect(service.events == ["start:A", "stop:-", "kill:ps-A", "start:B", "stop:-", "kill:ps-B"])
    }

    @Test func bitrateCapAppliesWhenTheChannelRetunesAndAdvances() async throws {
        let service = RecordingPlaybackService()
        let clip = try fixture()
        service.streamURLs = ["A": clip, "B": clip]
        service.delayedItemIDs = ["A"]
        let anchor = Date()
        let vm = try makePlayer([video("A"), video("B")], anchor: anchor, service: service)
        defer { vm.stopPlayback() }
        vm.beginPlayback()
        try await wait { vm.hasStartedPlaying }
        #expect(vm.pickerQualities == StreamingQuality.allCases)
        vm.selectStreamingQuality(.mbps2)
        try await wait { service.requestedCaps.contains(2_000_000) }
        #expect(!vm.hasStartedPlaying)
        #expect(!vm.isLibraryChannelPaused)
        try await wait { vm.hasStartedPlaying && vm.playbackTime > 0 }
        #expect(vm.displayedStreamingQuality == .mbps2)
        try await wait { vm.item.id == "B" && vm.hasStartedPlaying && vm.playbackTime > 0 }
        let caps = zip(service.playbackInfoRequests, service.requestedCaps)
        #expect(caps.contains { $0 == "B" && $1 == 2_000_000 })
        let restricted = try makePlayer([video("C")], anchor: anchor, service: service, canTranscode: false)
        #expect(!restricted.supportsQualityChoice)
    }

    @Test func aMissingVideoKeepsItsSlotAndTheFollowingClipPlays() async throws {
        let service = RecordingPlaybackService()
        service.streamURLs = ["B": try fixture()]
        let vm = try makePlayer([video("A", seconds: 2), video("B")], anchor: Date(), service: service)
        defer { vm.stopPlayback() }
        vm.beginPlayback()
        try await wait { vm.errorMessage != nil && vm.canRetryAfterOutage }
        #expect(vm.errorMessage?.contains("B") == true)
        try await wait { vm.item.id == "B" && vm.hasStartedPlaying }
        #expect(vm.errorMessage == nil)
    }

    @Test func resumingAfterAPausedBoundaryRejoinsTheGuide() async throws {
        let service = RecordingPlaybackService()
        let clip = try fixture()
        service.streamURLs = ["A": clip, "B": clip]
        let anchor = Date()
        let vm = try makePlayer([video("A"), video("B")], anchor: anchor, service: service)
        defer { vm.stopPlayback() }
        vm.beginPlayback()
        try await wait { vm.item.id == "A" && vm.hasStartedPlaying && vm.playbackTime > 0 }
        let nextStart = try #require(vm.libraryChannelProgram?.end)
        #expect(vm.clampedScrubProgress(1) < 0.9)
        vm.togglePlayPause()
        try await wait { vm.isLibraryChannelPaused }
        try await wait { Date().timeIntervalSince(nextStart) >= 0.75 }
        #expect(vm.item.id == "A" && vm.player.state == .paused)
        let resumedAt = Date()
        vm.togglePlayPause()
        try await wait { vm.item.id == "B" && vm.hasStartedPlaying && service.startedReports.last?.sessionItem?.id == "B" }
        let report = try #require(service.startedReports.last)
        let start = report.positionTicks.ticksToSeconds
        let requestedPosition = resumedAt.timeIntervalSince(nextStart)
        #expect(vm.libraryChannelProgram?.start == nextStart)
        #expect((requestedPosition - 0.001...requestedPosition + 1.5).contains(start))
        try await wait { vm.playbackTime + 0.3 >= start }
        #expect(!vm.isLibraryChannelPaused)
    }
}
