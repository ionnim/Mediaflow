import AetherEngine
import AVFoundation

// The pinned upstream package offers only a mono mix. The Mediaflow
// workspace supplies a concrete preferredLoopbackMix on AudioTapChannels,
// which takes precedence over this protocol extension at compile time.
private protocol StandardTap {}
extension AudioTapChannels: StandardTap {}
private extension StandardTap {
    static var preferredLoopbackMix: AudioTapChannels { .downmix }
}

/// The engine supports one tap per load. Each subscriber has its own bounded queue.
@MainActor
final class PlaybackPCM {
    static var loopbackMix: AudioTapChannels {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        AudioTapChannels.preferredLoopbackMix
        #else
        .downmix
        #endif
    }

    struct Subscription {
        let stream: AsyncStream<PlaybackHapticPCM>
        let stop: @MainActor () -> Void
    }

    private var readers: [UUID: AsyncStream<PlaybackHapticPCM>.Continuation] = [:]
    // Aether may deliver up to 12 seconds ahead. A listener joining an existing tap
    // must start at the playhead, not at the next decoder delivery.
    private var upcoming: [PlaybackHapticPCM] = []
    private var pump: Task<Void, Never>?
    private var generation = UUID()

    func tap(_ player: AetherEngine, channels: AudioTapChannels) -> Subscription {
        if pump != nil && !player.audioTapHasDeliverySource { finish() }
        if pump == nil {
            let input = player.installAudioTap(channels: channels)
            pump = Task { [weak self, weak player, generation] in
                for await frame in input {
                    guard let self, let player, generation == self.generation else { return }
                    let sample = PlaybackHapticPCM(buffer: frame.buffer, timestamp: frame.sourceTime,
                                                  discontinuity: frame.discontinuity)
                    if sample.discontinuity { upcoming.removeAll() }
                    if let now = Self.position(player) {
                        upcoming.removeAll { $0.timestamp < now || $0.timestamp > now + 12 }
                        if sample.timestamp >= now && sample.timestamp <= now + 12 {
                            if upcoming.count == 160 { upcoming.removeFirst() }
                            upcoming.append(sample)
                        }
                    }
                    for reader in readers.values { reader.yield(sample) }
                }
                if self?.generation == generation { self?.finish() }
            }
        }
        let id = UUID()
        let (stream, continuation) = AsyncStream<PlaybackHapticPCM>.makeStream(bufferingPolicy: .bufferingNewest(256))
        if let now = Self.position(player) {
            for frame in upcoming where frame.timestamp >= now { continuation.yield(frame) }
        }
        readers[id] = continuation
        return Subscription(stream: stream) { [weak self, weak player] in
            guard let self, let reader = readers.removeValue(forKey: id) else { return }
            reader.finish()
            if readers.isEmpty {
                finish()
                player?.removeAudioTap()
            }
        }
    }

    private func finish() {
        generation = UUID()
        pump?.cancel()
        pump = nil
        for reader in readers.values { reader.finish() }
        readers.removeAll()
        upcoming.removeAll()
    }

    func music(_ player: AetherEngine) -> Subscription? {
        switch player.videoRoute {
        case .software, .loopback:
            // Both subscribers have to agree even when recognition starts first.
            return tap(player, channels: player.videoRoute == .loopback ? Self.loopbackMix : .downmix)
        case .remoteBypass:
            // Never invoke the engine's remote HLS reader or replace a playing audio mix.
            guard #available(iOS 27, macOS 27, tvOS 27, *),
                  let item = player.currentAVPlayer?.currentItem, let clock = item.timebase else { return nil }
            let reader = PlayerItemHapticAudio(format: .init(standardFormatWithSampleRate: 48000, channels: 2)!)
            item.add(reader.output)
            return Subscription(stream: reader.samples(timebase: clock) { $0 }) {
                item.remove(reader.output)
            }
        default: return nil
        }
    }

    static func position(_ player: AetherEngine) -> Double? {
        switch player.videoRoute {
        case .software:
            guard let clock = player.softwarePresentationTimebase else { return nil }
            return CMTimebaseGetTime(clock).seconds - player.audioDelaySeconds
        case .loopback:
            guard let time = player.currentAVPlayer?.currentTime().seconds else { return nil }
            return player.presentationAxisMap.sourceSeconds(forItemSeconds: time)
        case .remoteBypass: return player.currentAVPlayer?.currentTime().seconds
        default: return nil
        }
    }
}
