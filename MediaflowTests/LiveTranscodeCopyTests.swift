import Foundation
import Testing
import AetherEngine
@testable import Mediaflow

/// Sodalite#262: a live remux whose only reason is `AudioCodecNotSupported` copies plain AAC, so it
/// must lose to the tuner file. A reconnect to the remux replays it from the moment of the tune; the
/// tuner file joins near live.
@Suite("Live transcode copy (#262)")
@MainActor
struct LiveTranscodeCopyTests {

    /// The shape of the reporter's TranscodingUrl (Jellyfin 12.1, M3U tuner behind Dispatcharr).
    nonisolated private static func remuxURL(_ extra: String = "", audioCodecs: String = "aac,ac3,eac3,mp3,mp2") -> String {
        "/videos/ch1/stream.ts?DeviceId=dev&MediaSourceId=src&VideoCodec=h264,hevc,mpeg2video,vc1,mpeg4"
            + "&AudioCodec=\(audioCodecs)&AudioStreamIndex=-1&VideoBitrate=199808000&AudioBitrate=192000"
            + "&LiveStreamId=live-ch1&TranscodingMaxAudioChannels=2"
            + "&TranscodeReasons=AudioCodecNotSupported,DirectPlayError" + extra
    }

    nonisolated struct Audio: Sendable, CustomTestStringConvertible {
        var codec: String?
        var channels: Int?
        var bitRate: Int?
        var testDescription: String { "\(codec ?? "?") \(channels.map(String.init) ?? "?")ch" }

        var json: [String: Any] {
            var object: [String: Any] = ["Type": "Audio", "Index": -1]
            object["Codec"] = codec
            object["Channels"] = channels
            object["BitRate"] = bitRate
            return object
        }
    }

    private static func source(transcodingURL: String?, audio: [Audio]) throws -> PlaybackMediaSource {
        var streams: [[String: Any]] = [["Type": "Video", "Codec": "h264", "Index": -1]]
        streams += audio.map(\.json)
        var object: [String: Any] = [
            "Id": "src", "Container": "ts", "LiveStreamId": "live-ch1",
            "Path": "https://jf.example/LiveTv/LiveStreamFiles/8a26baf2/stream.ts",
            "SupportsTranscoding": true, "MediaStreams": streams,
            "TranscodeReasons": ["AudioCodecNotSupported", "DirectPlayError"],
        ]
        object["TranscodingUrl"] = transcodingURL
        return try JSONDecoder().decode(PlaybackMediaSource.self,
                                        from: JSONSerialization.data(withJSONObject: object))
    }

    private static let stereoAAC = Audio(codec: "aac", channels: 2, bitRate: 128_000)

    @Test("a dropped direct feed renegotiates once with Jellyfin, preserving the channel and audio selection")
    func sourceResetRenegotiatesOnce() async throws {
        let http = DroppedLiveSourceHTTP()
        let client = JellyfinClient(httpClient: http)
        client.baseURL = URL(string: "https://jf.example")
        let channel = JellyfinChannel(id: "reset-channel", name: "Live", channelNumber: "81",
                                      imageTags: nil, currentProgram: nil, userData: nil)
        let suite = "test.live.reconnect.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let vm = PlayerViewModel(
            item: JellyfinItem(liveChannel: channel, program: nil), startFromBeginning: true,
            playbackService: JellyfinPlaybackService(client: client), userID: "test",
            preferences: PlaybackPreferences(store: defaults), isLiveSession: true,
            liveChannel: channel, engine: try AetherEngine())
        defer {
            vm.stopPlayback()
            defaults.removePersistentDomain(forName: suite)
        }
        // The global gate may have an unrelated test's close in flight.
        vm.liveTunerCloseSettle = 0.1
        vm.usedDirectLivePath = true
        vm.pendingLiveAudioStreamIndex = 3
        vm.handleLiveSourceReset()
        vm.handleLiveSourceReset()
        #expect(vm.liveRetuneInFlight)
        #expect(vm.liveRetuneCount == 1)
        #expect(vm.didAttemptLiveFallback)
        #expect(!vm.usedDirectLivePath)

        // The simulated server stays offline. A failed recovery must release the spinner and
        // its in-flight latch, and another immediate reset must not open yet another tuner.
        let deadline = ContinuousClock.now + .seconds(5)
        while vm.liveRetuneInFlight, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!vm.liveRetuneInFlight)
        #expect(http.openedChannels == [channel.id])
        #expect(vm.pendingLiveAudioStreamIndex == 3)
        #expect(!vm.hostLoadActive)
        #expect(vm.errorMessage != nil)
        vm.handleLiveSourceReset()
        #expect(vm.liveRetuneCount == 1)
        #expect(!vm.liveRetuneInFlight)
    }

    @Test("the reporter's channel: AAC stereo that the job copies is not a re-encode")
    func aacCopyIsNotAReencode() throws {
        let source = try Self.source(transcodingURL: Self.remuxURL(), audio: [Self.stereoAAC])
        let audioStreams = (source.mediaStreams ?? []).filter { $0.type == .audio }
        let reencode = PlayerViewModel.liveTranscodeIsRealReencode(
            transcodeReasons: source.transcodeReasons, transcodingURL: source.transcodingUrl, audioStreams: audioStreams)
        #expect(!reencode)
        #expect(!PlayerViewModel.liveNeedsVideoReencode(
            transcodeReasons: source.transcodeReasons, transcodingURL: source.transcodingUrl))
        #expect(!PlayerViewModel.liveServerOffersAudioReencode(
            transcodeReasons: source.transcodeReasons, transcodingURL: source.transcodingUrl, audioStreams: audioStreams))
        #expect(source.transcodeReasons == ["AudioCodecNotSupported", "DirectPlayError"])
    }

    @Test("so the tuner file wins over the remux")
    func tunerFileWinsOverTheCopy() throws {
        let source = try Self.source(transcodingURL: Self.remuxURL(), audio: [Self.stereoAAC])
        let audioStreams = (source.mediaStreams ?? []).filter { $0.type == .audio }
        let reencode = PlayerViewModel.liveTranscodeIsRealReencode(
            transcodeReasons: source.transcodeReasons, transcodingURL: source.transcodingUrl, audioStreams: audioStreams)
        let transcode = try #require(URL(string: "https://jf.example/videos/ch1/stream.ts"))
        let tuner = try #require(URL(string: "https://jf.example/LiveTv/LiveStreamFiles/8a26baf2/stream.ts"))
        #expect(PlayerViewModel.chooseLiveServerRoute(
            transcodeURL: transcode, tunerFileURL: tuner, staticURL: nil,
            transcodeIsReencode: reencode) == .tunerFile(tuner))
    }

    @Test("anything the copy check cannot vouch for keeps the re-encode verdict", arguments: [
        // A codec outside the URL's list (the AC-4 case of #100).
        (remuxURL(), [Audio(codec: "ac4", channels: 2, bitRate: nil)]),
        // More channels than the cap.
        (remuxURL(), [Audio(codec: "ac3", channels: 6, bitRate: nil)]),
        // Channels unknown while a cap is set.
        (remuxURL(), [Audio(codec: "aac", channels: nil, bitRate: nil)]),
        // Codec unknown.
        (remuxURL(), [Audio(codec: nil, channels: 2, bitRate: nil)]),
        // A known bitrate over the cap.
        (remuxURL(), [Audio(codec: "aac", channels: 2, bitRate: 320_000)]),
        // A second track the job may map that it cannot copy.
        (remuxURL(), [Audio(codec: "aac", channels: 2, bitRate: nil), Audio(codec: "ac4", channels: 2, bitRate: nil)]),
        // The server forbids the copy outright.
        (remuxURL("&allowAudioStreamCopy=false"), [Audio(codec: "aac", channels: 2, bitRate: nil)]),
        // A sample rate cap, against a rate the answer does not carry.
        (remuxURL("&AudioSampleRate=44100"), [Audio(codec: "aac", channels: 2, bitRate: nil)]),
        // The codec's own channel option overrides the general cap.
        (remuxURL("&aac-audiochannels=1"), [Audio(codec: "aac", channels: 2, bitRate: nil)]),
        // No audio codec list at all.
        ("/videos/ch1/stream.ts?TranscodeReasons=AudioCodecNotSupported&PlaySessionId=ps1", [Audio(codec: "aac", channels: 2, bitRate: nil)]),
        // No audio stream reported.
        (remuxURL(), []),
    ] as [(String, [Audio])])
    func uncertainStaysAReencode(_ url: String, _ audio: [Audio]) throws {
        let source = try Self.source(transcodingURL: url, audio: audio)
        let audioStreams = (source.mediaStreams ?? []).filter { $0.type == .audio }
        let reencode = PlayerViewModel.liveTranscodeIsRealReencode(
            transcodeReasons: source.transcodeReasons, transcodingURL: source.transcodingUrl, audioStreams: audioStreams)
        #expect(reencode)
    }

    @Test("a video reason stays a re-encode whatever the audio does")
    func videoReasonStillCounts() throws {
        let source = try Self.source(transcodingURL: Self.remuxURL(), audio: [Self.stereoAAC])
        let audioStreams = (source.mediaStreams ?? []).filter { $0.type == .audio }
        #expect(PlayerViewModel.liveTranscodeIsRealReencode(
            transcodeReasons: ["VideoCodecNotSupported"], transcodingURL: source.transcodingUrl,
            audioStreams: audioStreams))
    }
}

private final class DroppedLiveSourceHTTP: HTTPClientProtocol, @unchecked Sendable {
    private(set) var openedChannels: [String] = []

    func requestData(baseURL: URL, endpoint: APIEndpoint,
                     headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
        if case .livePlaybackInfo(let id, _, _, _, true) = endpoint as? JellyfinEndpoint {
            openedChannels.append(id)
        }
        throw URLError(.networkConnectionLost)
    }

    func request(baseURL: URL, endpoint: APIEndpoint, headers: [String: String]) async throws {
        throw URLError(.unsupportedURL)
    }

    func request<T: Decodable & Sendable>(baseURL: URL, endpoint: APIEndpoint,
                                         headers: [String: String], responseType: T.Type) async throws -> T {
        throw URLError(.unsupportedURL)
    }
}
