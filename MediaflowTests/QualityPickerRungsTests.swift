import Foundation
import Testing
@testable import Mediaflow

/// upstream #87: a rung the file already fits under plays the original, so offering it is a choice that
/// changes nothing. The player's picker lists Original and only the rungs that actually transcode.
@MainActor
struct QualityPickerRungsTests {
    @Test func onlyTheRungsThatBiteAreOffered() {
        #expect(StreamingQuality.pickerQualities(sourceBitrate: 17_000_000) == [.original, .mbps10, .mbps4, .mbps2])
        #expect(StreamingQuality.pickerQualities(sourceBitrate: 3_000_000) == [.original, .mbps2])
        #expect(StreamingQuality.pickerQualities(sourceBitrate: 4_000_000) == [.original, .mbps2])
    }

    @Test func aFileUnderEveryRungOffersOnlyTheOriginal() {
        #expect(StreamingQuality.pickerQualities(sourceBitrate: 1_500_000) == [.original])
    }

    /// upstream #202: without video transcoding every rung plays the original.
    @Test func aUserWithoutVideoTranscodingIsOfferedOnlyTheOriginal() {
        #expect(StreamingQuality.pickerQualities(sourceBitrate: 29_000_000, canTranscodeVideo: false) == [.original])
        #expect(StreamingQuality.pickerQualities(sourceBitrate: nil, canTranscodeVideo: false) == [.original])
    }

    @Test func anUnknownBitrateOffersOnlyTheSourceAndAnyActiveCap() {
        #expect(StreamingQuality.pickerQualities(sourceBitrate: nil) == [.original])
        #expect(StreamingQuality.pickerQualities(sourceBitrate: 0) == [.original])
        #expect(StreamingQuality.pickerQualities(sourceBitrate: nil, activeCap: .mbps4) == [.original, .mbps4])
    }

    /// A default of "Up to 20" on a 3 Mbit/s episode plays the original, so the picker marks Original.
    @Test func aRungThatDoesNotBiteShowsAsOriginal() {
        #expect(PlayerViewModel.displayedQuality(effective: .mbps20, sourceBitrate: 3_000_000) == .original)
        #expect(PlayerViewModel.displayedQuality(effective: .mbps2, sourceBitrate: 3_000_000) == .mbps2)
    }

    private func makeViewModel(
        _ service: RecordingPlaybackService,
        itemJSON: String = #"{"Id":"ep-1","Name":"Episode","Type":"Episode","RunTimeTicks":36000000000}"#
    ) throws -> PlayerViewModel {
        let item = try JSONDecoder().decode(
            JellyfinItem.self,
            from: Data(itemJSON.utf8))
        return PlayerViewModel(
            item: item, startFromBeginning: false, playbackService: service, userID: "user",
            preferences: PlaybackPreferences(store: UserDefaults(suiteName: "test.rungs.\(UUID().uuidString)")!))
    }

    @Test func anSDVersionUsesItsOwnMetadataWhenPlaybackInfoHasNoBitrate() throws {
        let vm = try makeViewModel(RecordingPlaybackService(), itemJSON: #"""
        {"Id":"ep-1","Name":"Episode","Type":"Episode","MediaSources":[
          {"Id":"hd","Bitrate":45000000,"MediaStreams":[{"Index":0,"Type":"Video","Width":1920,"Height":1080}]},
          {"Id":"sd","Bitrate":3000000,"MediaStreams":[{"Index":0,"Type":"Video","Width":640,"Height":480}]}
        ]}
        """#)
        vm.activePlaybackSource = try JSONDecoder().decode(
            PlaybackMediaSource.self, from: Data(#"{"Id":"sd","Bitrate":0}"#.utf8))

        #expect(vm.pickerQualities == [.original, .mbps2])
        #expect(vm.qualityPickerHint(.original, showsPlaybackStatus: false) == "480p")
        #expect(vm.qualityPickerHint(.mbps2, showsPlaybackStatus: false) == "480p")
    }

    @Test func aLowBitrateEpisodeUsesTheVideoTrackWhenTheTotalIsMissing() throws {
        let vm = try makeViewModel(RecordingPlaybackService())
        vm.activePlaybackSource = try JSONDecoder().decode(PlaybackMediaSource.self, from: Data(#"""
        {"Id":"sd","MediaStreams":[{"Index":0,"Type":"Video","Width":720,"Height":480,"BitRate":1500000}]}
        """#.utf8))

        #expect(vm.pickerQualities == [.original])
        #expect(!vm.supportsQualityChoice)
    }

    /// Switching between two rungs that both play the original restarts nothing.
    @Test func aSwitchThatChangesNothingDoesNotRestart() async throws {
        let service = RecordingPlaybackService()
        let vm = try makeViewModel(service)
        vm.streamingQuality = .mbps20
        vm.activePlayMethod = .directPlay
        vm.activePlaybackSource = try JSONDecoder().decode(
            PlaybackMediaSource.self, from: Data(#"{"Id":"src-1","Bitrate":3000000}"#.utf8))
        vm.hasReportedStart = true
        vm.playSessionID = "ps-1"

        vm.selectStreamingQuality(.original)
        try? await Task.sleep(for: .milliseconds(200))

        #expect(vm.streamingQuality == .original)
        #expect(service.stoppedReports.isEmpty)
        #expect(service.killedEncodings.isEmpty)
        #expect(service.requestedCaps.isEmpty)
    }
}
