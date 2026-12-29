import AetherEngine
import Foundation
import Testing
@testable import Mediaflow

@MainActor
@Suite("Mediaflow playback with AetherEngine", .serialized)
struct EnginePlaybackSmokeTests {
    /// Use a real sidecar and the app's local sample. Only the system caption request and
    /// the audio-language change are injected, without touching the device's volume.
    private func withCaptionPlayer(_ check: (PlayerViewModel) throws -> Void) async throws {
        let suite = "player.captions.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = PlaybackPreferences(store: defaults)
        preferences.preferredAudioLanguage = "ru"
        let video = try #require(Bundle.main.url(forResource: "FirstRunAction", withExtension: "mp4"))
        let srt = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).srt")
        try "1\n00:00:00,000 --> 00:00:03,000\nTest\n\n".write(to: srt, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: srt) }
        let engine = try AetherEngine()
        defer { engine.stop() }
        let item = try JSONDecoder().decode(JellyfinItem.self, from: Data(#"{"Id":"test","Name":"Sample","Type":"Movie"}"#.utf8))
        let model = PlayerViewModel(item: item, startFromBeginning: false,
            playbackService: JellyfinPlaybackService(client: JellyfinClient()), userID: "test",
            preferences: preferences, trackMemory: TrackSelectionMemory(store: defaults), engine: engine)
        model.subtitleStreams = try JSONDecoder().decode([MediaStream].self, from: Data(
            #"[{"Index":7,"Type":"Subtitle","Language":"rus","Codec":"srt","IsExternal":true}]"#.utf8))
        let tracks = PlayerViewModel.externalSubtitleDescriptors(streams: model.subtitleStreams, playMethod: .directPlay) { _ in srt }
        model.externalEngineTrackIDs = tracks.mapping
        _ = try await engine.load(url: video, options: LoadOptions(externalSubtitles: tracks.descriptors, autoplay: false))
        try check(model)
    }

    @Test func acceptRemotePausePositionSeeksTheRunningEngine() async throws {
        let suite = "player.conflict.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = try #require(Bundle.main.url(forResource: "FirstRunAction", withExtension: "mp4"))
        let engine = try AetherEngine()
        defer { engine.stop() }
        _ = try await engine.load(url: url, startPosition: 1, options: LoadOptions(autoplay: false))
        let item = JellyfinItem(id: "film", name: "Test", type: .movie, runTimeTicks: 80_000_000)
        let model = PlayerViewModel(item: item, startFromBeginning: false,
            playbackService: JellyfinPlaybackService(client: JellyfinClient()), userID: "u",
            preferences: PlaybackPreferences(store: defaults), engine: engine)
        let owner = ProfileKey(serverID: "s", userID: "u")
        let remote = UserItemData(playbackPositionTicks: 40_000_000, playCount: 1, isFavorite: false,
                                  played: false, unplayedItemCount: nil, playedPercentage: nil, lastPlayedDate: nil)
        let service = FakeUserDataService(answers: [item.id: remote])
        let store = StreamingProgressStore(defaults: defaults) { _ in service }
        model.streamingProgress = (store, owner)
        model.playbackTime = 1
        let pause = PlaybackPause(store: store, profile: owner, itemID: item.id, ticks: 10_000_000)
        pause.baseline = remote.with(playbackPositionTicks: 10_000_000, playedPercentage: nil)
        model.playbackPause = pause
        model.togglePlayPause()
        await model.resumeCheck?.value
        let conflict = try #require(model.playbackConflict)
        #expect(engine.state == .paused)
        model.resolvePlaybackConflict(conflict, useServer: true)
        await model.resumeCheck?.value
        let timeout = ContinuousClock.now.advanced(by: .seconds(3))
        while engine.currentTime < 3.9 && .now < timeout { try await Task.sleep(for: .milliseconds(10)) }
        let actual = engine.currentTime
        print("[ResumeFixture] requested=4.0 engine=\(actual)")
        #expect(actual >= 3.9 && actual < 4.7)
        #expect(engine.state == .playing)
        #expect(model.playbackPause == nil)
        #expect(service.updates.isEmpty)
    }

    @Test func foreignCaptionsEndOnPreferredAudio() async throws {
        try await withCaptionPlayer { model in
            let key = try #require(model.memoryScopeKey)
            model.applyPreferredSubtitle(forAudioLanguage: "eng")
            #expect(model.activeSubtitleIndex == 7)
            #expect(model.player.activeSubtitleTrackIndex == model.externalEngineTrackIDs[7])
            model.applyPreferredSubtitle(forAudioLanguage: "jpn")
            #expect(model.activeSubtitleIndex == 7)
            model.applyPreferredSubtitle(forAudioLanguage: "rus")
            #expect(model.activeSubtitleIndex == nil)
            #expect(model.player.activeSubtitleTrackIndex == nil)
            #expect(model.trackMemory?.entry(for: key)?.subtitle == nil)
            model.preferences.autoSubtitleForForeignAudio = false
            model.applyPreferredSubtitle(forAudioLanguage: "eng")
            #expect(model.activeSubtitleIndex == nil)
        }
    }

    @Test func firstVolumeStepEndsMuteEvenAfterReload() async throws {
        try await withCaptionPlayer { model in
            model.handleSystemCaptionRequest(.init(language: "en"), volume: 0.08)
            #expect(model.activeSubtitleIndex == 7)
            model.closeSystemCaptionWindowIfAudible(volume: 0)
            let carry = model.sessionCarry
            model.resetTrackState(clearsStreams: false)
            model.applySessionCarry(carry, audioLanguage: "rus", volume: 0)
            #expect(model.activeSubtitleIndex == 7)
            model.closeSystemCaptionWindowIfAudible(volume: 0.0625)
            #expect(model.activeSubtitleIndex == nil)
            #expect(model.player.activeSubtitleTrackIndex == nil)
            // A second reload finishes after the device is already audible.
            model.resetTrackState(clearsStreams: false)
            model.applySessionCarry(carry, audioLanguage: "rus", volume: 0.5)
            #expect(model.activeSubtitleIndex == nil)
        }
    }

    @Test(arguments: [true, false])
    func overlappingCaptionsEndOnlyAfterBothReasonsClear(muteFirst: Bool) async throws {
        try await withCaptionPlayer { model in
            if muteFirst { model.handleSystemCaptionRequest(.init(language: "ru"), volume: 0) }
            model.applyPreferredSubtitle(forAudioLanguage: "en")
            if !muteFirst { model.handleSystemCaptionRequest(.init(language: "ru"), volume: 0) }
            #expect(model.activeSubtitleIndex == 7)
            if muteFirst {
                model.closeSystemCaptionWindowIfAudible(volume: 0.6)
                #expect(model.activeSubtitleIndex == 7)
                model.applyPreferredSubtitle(forAudioLanguage: "ru")
            } else {
                model.applyPreferredSubtitle(forAudioLanguage: "ru")
                #expect(model.activeSubtitleIndex == 7)
                model.closeSystemCaptionWindowIfAudible(volume: 0.6)
            }
            #expect(model.activeSubtitleIndex == nil)
            #expect(model.player.activeSubtitleTrackIndex == nil)
        }
    }

    @Test func manualSubtitleChoiceOutlivesBothAutomaticTriggers() async throws {
        try await withCaptionPlayer { model in
            model.applyPreferredSubtitle(forAudioLanguage: "eng")
            model.handleSystemCaptionRequest(.init(language: "ru"), volume: 0)
            model.selectSubtitleTrack(id: 7, userInitiated: true)
            model.closeSystemCaptionWindowIfAudible(volume: 1)
            model.applyPreferredSubtitle(forAudioLanguage: "ru")
            #expect(model.activeSubtitleIndex == 7)
            let carry = model.sessionCarry
            model.resetTrackState(clearsStreams: false)
            model.applySessionCarry(carry, audioLanguage: "eng", volume: 1)
            model.applyPreferredSubtitle(forAudioLanguage: "ru")
            #expect(model.activeSubtitleIndex == 7)
            model.selectSubtitleTrack(id: nil, userInitiated: true)
            model.applyPreferredSubtitle(forAudioLanguage: "eng")
            #expect(model.activeSubtitleIndex == nil)
        }
    }

    @Test func audioReloadReevaluatesAutomaticCaptions() async throws {
        try await withCaptionPlayer { model in
            let original = model.sessionCarry
            model.resetTrackState(clearsStreams: false)
            model.applySessionCarry(original, audioLanguage: "en", volume: 1)
            #expect(model.activeSubtitleIndex == 7)
            let foreign = model.sessionCarry
            model.resetTrackState(clearsStreams: false)
            model.applySessionCarry(foreign, audioLanguage: "ru", volume: 1)
            #expect(model.activeSubtitleIndex == nil)
            model.preferences.preferredSubtitleLanguage = "ru"
            model.applyPreferredSubtitle(forAudioLanguage: "eng")
            model.applyPreferredSubtitle(forAudioLanguage: "ru")
            #expect(model.activeSubtitleIndex == 7)
        }
    }

    @Test(arguments: [true, false])
    func openAndReopenVideoWithUpscaling(decomb: Bool) async throws {
        let url = try #require(Bundle.main.url(forResource: "FirstRunAction", withExtension: "mp4"))
        let engine = try AetherEngine()
        defer { engine.stop() }
        let options = LoadOptions(
            upscalesLowResolutionVideo: true, upscalesFullHDVideo: true,
            ewaLanczos: PlayerViewModel.ewaLanczos, autoplay: false,
            deinterlaceDecomb: decomb
        )
        let probe = try await engine.load(url: url, options: options)
        let video = try #require(probe)
        #expect(video.videoWidth > 0 && video.videoHeight > 0)
        #expect(video.durationSeconds > 0)
        engine.stop()
        #expect(engine.state == .idle)
        let resumed = try await engine.load(url: url, startPosition: video.durationSeconds / 2, options: options)
        #expect(resumed?.videoCodecID == video.videoCodecID)
    }
}
