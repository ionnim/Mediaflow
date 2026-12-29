import AVFoundation
import AetherEngine
import Combine
import ShazamKit
import SwiftUI

nonisolated struct RecognizedSong: Sendable {
    let title: String
    let artist: String?
    let artwork: URL?
    let link: URL?

    init?(title: String?, artist: String?, artwork: URL?, link: URL?, musicID: String?) {
        guard let title, !title.isEmpty else { return nil }
        if let link {
            guard link.scheme == "https", link.host == "music.apple.com",
                  link.pathComponents.count > 2 else { return nil }
        } else if musicID != nil { return nil }
        self.title = title
        self.artist = artist
        self.artwork = artwork?.scheme == "https" ? artwork : nil
        self.link = link
    }
}

nonisolated enum MusicOutcome: Sendable {
    case listening, song(RecognizedSong), missed, silent, offline, unauthorized, unavailable, timeout, interrupted, missingLink

    static func failure(_ error: NSError) -> Self {
        var current = error
        for _ in 0..<5 {
            if let response = current.userInfo.values.compactMap({ $0 as? HTTPURLResponse }).first,
               [401, 403].contains(response.statusCode) { return .unauthorized }
            if current.domain == NSURLErrorDomain {
                switch current.code {
                case NSURLErrorUserAuthenticationRequired: return .unauthorized
                case NSURLErrorTimedOut: return .timeout
                case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
                     NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return .offline
                default: break
                }
            }
            guard let next = current.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
            current = next
        }
        return .missed
    }
}

nonisolated enum MusicCatalog {
    static func lookup(_ signature: SHSignature) async -> MusicOutcome {
        guard NetworkPathSnapshot.shared.isSatisfied != false else { return .offline }
        switch await SHSession().result(from: signature) {
        case .match(let match):
            guard let item = match.mediaItems.first else { return .missed }
            guard let song = RecognizedSong(title: item.title, artist: item.artist, artwork: item.artworkURL,
                                            link: item.appleMusicURL, musicID: item.appleMusicID) else { return .missingLink }
            return .song(song)
        case .noMatch: return .missed
        case .error(let error, _): return .failure(error as NSError)
        }
    }

    @concurrent static func identify(_ stream: AsyncStream<PlaybackHapticPCM>, start: Double,
                         position: @MainActor @Sendable () -> Double?,
                         captured: @MainActor @Sendable () -> Void,
                         match: @Sendable (SHSignature) async -> MusicOutcome = lookup) async -> MusicOutcome {
        let generator = SHSignatureGenerator()
        var frames = 0
        var audible = false
        var previous: Double?
        for await sample in stream {
            guard !Task.isCancelled, let end = sample.endTime else { return .unavailable }
            if sample.timestamp < start { continue }
            if let previous, sample.discontinuity || abs(previous - sample.timestamp) > 0.02 { return .interrupted }
            previous = end
            // The decoder can run seconds ahead. Never submit unplayed samples.
            while true {
                guard !Task.isCancelled, let now = await position(), now.isFinite else { return .interrupted }
                if end <= now { break }
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return .interrupted }
            }
            let input = sample.buffer
            let count = min(Int(input.frameLength), 6 * 48000 - frames)
            guard let mono = AVAudioPCMBuffer(pcmFormat: AetherEngine.audioTapFormat, frameCapacity: AVAudioFrameCount(count)),
                  let dst = mono.floatChannelData?[0], let src = input.floatChannelData else { return .unavailable }
            mono.frameLength = AVAudioFrameCount(count)
            let channels = Int(input.format.channelCount)
            // Discrete loopback buffers are WAVE 5.1/7.1, with LFE in
            // plane 3. Preserve the same mono sum as the speech/music tap.
            let discrete = channels == 6 || channels == 8
            for i in 0..<count {
                var sum: Float = 0
                if discrete {
                    sum = (src[0][i] + src[1][i]) * Float(0.5).squareRoot() + src[2][i]
                    for c in 4..<channels { sum += src[c][i] * 0.5 }
                } else {
                    for c in 0..<channels { sum += src[c][i] }
                    sum /= Float(channels)
                }
                dst[i] = sum
                if abs(dst[i]) > 0.00001 { audible = true }
            }
            do { try generator.append(mono, at: nil) } catch { return .unavailable }
            frames += count
            if frames == 6 * 48000 {
                await captured()
                guard audible, !Task.isCancelled else { return .silent }
                return await match(generator.signature())
            }
        }
        return .unavailable
    }
}

@Observable @MainActor
final class MusicAttempt {
    private(set) var outcome = MusicOutcome.listening
    private var worker: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var subscription: PlaybackPCM.Subscription?
    private var receivedPCM = false
    private var changes: AnyCancellable?
    private var id = UUID()

    func stop(_ result: MusicOutcome = .interrupted) {
        id = UUID()
        changes = nil
        worker?.cancel()
        worker = nil
        deadline?.cancel()
        deadline = nil
        releaseAudio()
        outcome = result
    }

    private func releaseAudio() {
        subscription?.stop()
        subscription = nil
    }

    func start(_ model: PlayerViewModel) {
        stop(.listening)
        let player = model.player
        guard NetworkPathSnapshot.shared.isSatisfied != false else { stop(.offline); return }
        guard model.isPlaying else { stop(.silent); return }
        if player.videoRoute == .software && player.audioTracks.isEmpty { stop(.silent); return }
        guard !player.isSeeking, !model.isScrubbing, !model.isPlayingPreroll,
              player.currentAVPlayer?.isExternalPlaybackActive != true,
              let start = PlaybackPCM.position(player), start.isFinite,
              let input = model.playbackPCM.music(player) else { stop(.unavailable); return }
        subscription = input
        receivedPCM = false
        let token = id
        changes = Publishers.Merge4(
            player.$isSeeking.dropFirst().filter { $0 }.map { _ in () },
            player.$videoRoute.removeDuplicates().dropFirst().map { _ in () },
            player.$activeAudioTrackIndex.removeDuplicates().dropFirst().map { _ in () },
            player.$currentAVPlayerItem.removeDuplicates(by: { $0 === $1 }).dropFirst().map { _ in () }
        ).sink { [weak self] in
            MainActor.assumeIsolated { if self?.id == token { self?.stop() } }
        }
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(18))
            guard self?.id == token else { return }
            self?.stop(self?.receivedPCM == true ? .timeout : .unavailable)
        }
        let position: @MainActor @Sendable () -> Double? = { [weak player, weak self] in
            guard let self, self.id == token else { return nil }
            self.receivedPCM = true
            return player.flatMap { PlaybackPCM.position($0) }
        }
        let captured: @MainActor @Sendable () -> Void = { [weak self] in
            if self?.id == token { self?.releaseAudio() }
        }
        let stream = input.stream
        worker = Task { [weak self] in
            let result = await MusicCatalog.identify(stream, start: start, position: position, captured: captured)
            if let self, id == token { stop(result) }
        }
    }
}

struct MusicPanel: View {
    let model: PlayerViewModel
    let close: () -> Void
    @State private var attempt = MusicAttempt()

    var body: some View {
        MusicResultView(outcome: attempt.outcome, retry: { attempt.start(model) }, close: close)
            .onAppear { attempt.start(model) }
            .onDisappear { attempt.stop() }
            .onChange(of: model.item.id) { attempt.stop(); close() }
            .onChange(of: model.playSessionID) { attempt.stop(); close() }
    }
}

struct MusicResultView: View {
    let outcome: MusicOutcome
    let retry: () -> Void
    let close: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 12) {
            switch outcome {
            case .listening:
                ProgressView()
                Text("recognition.listening")
                Button("common.cancel", action: close)
            case .song(let song):
                HStack(spacing: 16) {
                    if let artwork = song.artwork {
                        AsyncImage(url: artwork) { image in
                            image.resizable().scaledToFit().frame(width: 84, height: 84)
                        } placeholder: { EmptyView() }
                        .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading) {
                        Text(verbatim: song.title).font(.headline)
                        if let artist = song.artist { Text(verbatim: artist).foregroundStyle(.secondary) }
                        if let link = song.link {
                            Link(destination: link) {
                                Image(locale.language.languageCode == "ru" ? "MusicBadgeRU" : "MusicBadgeEN")
                                    .renderingMode(.original).resizable().scaledToFit()
                                    .frame(height: 40).padding(.vertical, 10)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("recognition.listen")
                        }
                    }
                }
                Button("common.done", action: close)
            default:
                Text(message).multilineTextAlignment(.center)
                HStack {
                    Button("common.retry", action: retry)
                    Button("common.done", action: close)
                }
            }
        }
        .buttonStyle(.glass)
        .foregroundStyle(.primary)
        .padding()
        .frame(maxWidth: .infinity)
    }

    private var message: LocalizedStringKey {
        switch outcome {
        case .silent: "recognition.silent"
        case .offline: "recognition.offline"
        case .unauthorized: "recognition.unauthorized"
        case .unavailable: "recognition.unavailable"
        case .timeout: "recognition.timeout"
        case .interrupted: "recognition.interrupted"
        case .missingLink: "recognition.link"
        default: "recognition.missed"
        }
    }
}
