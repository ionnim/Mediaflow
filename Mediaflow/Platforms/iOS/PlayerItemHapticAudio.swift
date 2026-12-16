import AVFoundation
import AudioToolbox
import MediaToolbox
import Synchronization

/// Decoded audio from Jellyfin HLS transcodes on the playing AVPlayerItem.
/// The tap observes the selected mix and leaves all rendered frames intact.
@available(iOS 27, *)
@MainActor
final class PlayerItemHapticMix {
    private weak var item: AVPlayerItem?
    private let tap: MTAudioProcessingTap
    private let ring: MixTapRing

    nonisolated static func accepts(timestamp: Double, frames: Int, itemTime: Double) -> Bool {
        guard timestamp.isFinite, itemTime.isFinite, frames > 0 else { return false }
        let end = timestamp + Double(frames) / Double(PlaybackHapticAnalysis.sampleRate)
        return end >= itemTime - 0.075 && timestamp <= itemTime + 2
    }

    init?(item: AVPlayerItem) {
        guard item.audioMix == nil,
              let format = AVAudioFormat(standardFormatWithSampleRate: Double(PlaybackHapticAnalysis.sampleRate), channels: 2) else { return nil }
        let ring = MixTapRing(format: format)
        guard let tap = ring.makeTap() else { return nil }
        let parameters = AVMutableAudioMixInputParameters()
        // The default parameters use the special AVAudioMixInputParametersTrackMixID.
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        self.item = item
        self.tap = tap
        self.ring = ring
        item.audioMix = mix
    }

    func samples(timebase: CMTimebase? = nil) -> AsyncStream<PlaybackHapticPCM> {
        // Called only after the previous single consumer finished.
        ring.discardPending()
        return AsyncStream(unfolding: { [ring] in await ring.next(timebase: timebase) })
    }

    func detach() {
        ring.stop()
        defer { item = nil }
        guard let item, let installed = item.audioMix?.inputParameters, installed.count == 1,
              installed[0].audioTapProcessor === tap else { return }
        item.audioMix = nil
    }

    isolated deinit { detach() }
}

@available(iOS 27, *)
private nonisolated final class MixTapRing: @unchecked Sendable {
    private struct Slot {
        var time: CMTime = .invalid
        var count = 0
        var width = 0
        var planar = false
        var floating = false
        var gap = true
    }
    private static let capacity = 16
    private static let frames = 8192
    private static let stride = frames * 2 * MemoryLayout<Float>.size

    // Exactly one producer (MediaToolbox) and one detached consumer.
    // The producer does not retain Swift objects or allocate in process().
    private struct Storage: ~Copyable {
        let stopped = Atomic<Bool>(false)
        let head = Atomic<UInt32>(0)
        let tail = Atomic<UInt32>(0)
        let slots: UnsafeMutablePointer<Slot>
        let bytes: UnsafeMutableRawPointer
        let state: UnsafeMutablePointer<Slot> // only accessed by prepare/process
        var owner: UnsafeMutableRawPointer?
    }
    private let memory: UnsafeMutablePointer<Storage>
    private let format: AVAudioFormat

    init(format: AVAudioFormat) {
        self.format = format
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: Self.stride * Self.capacity, alignment: 64)
        memset(bytes, 0, Self.stride * Self.capacity)
        let slots = UnsafeMutablePointer<Slot>.allocate(capacity: Self.capacity + 1)
        slots.initialize(repeating: Slot(), count: Self.capacity + 1)
        memory = .allocate(capacity: 1)
        memory.initialize(to: Storage(slots: slots, bytes: bytes, state: slots + Self.capacity, owner: nil))
    }

    deinit {
        memory.pointee.bytes.deallocate()
        memory.pointee.slots.deinitialize(count: Self.capacity + 1)
        memory.pointee.slots.deallocate()
        memory.deinitialize(count: 1)
        memory.deallocate()
    }

    func stop() { memory.pointee.stopped.store(true, ordering: .releasing) }

    func discardPending() {
        let head = memory.pointee.head.load(ordering: .acquiring)
        memory.pointee.tail.store(head, ordering: .releasing)
    }

    func makeTap() -> MTAudioProcessingTap? {
        // Acquire the tap's reference inside init, balanced by finalize even
        // if creation fails after invoking init. No ring -> tap ownership.
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(self).toOpaque(),
            init: { _, client, storage in
                guard let client else { return }
                let owner = Unmanaged<MixTapRing>.fromOpaque(client).retain()
                let p = owner.takeUnretainedValue().memory
                p.pointee.owner = client
                storage.pointee = UnsafeMutableRawPointer(p)
            }, finalize: { tap in
                let p = MTAudioProcessingTapGetStorage(tap).assumingMemoryBound(to: Storage.self)
                if let owner = p.pointee.owner { Unmanaged<MixTapRing>.fromOpaque(owner).release() }
            }, prepare: { tap, _, description in
                let p = MTAudioProcessingTapGetStorage(tap).assumingMemoryBound(to: Storage.self)
                let d = description.pointee
                let floating = d.mFormatFlags & kAudioFormatFlagIsFloat != 0
                let planar = d.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
                let width = Int(d.mBitsPerChannel / 8)
                p.pointee.state.pointee = Slot()
                guard d.mFormatID == kAudioFormatLinearPCM, d.mSampleRate == Double(PlaybackHapticAnalysis.sampleRate), d.mChannelsPerFrame == 2,
                      d.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
                      d.mBitsPerChannel == 32 || (d.mBitsPerChannel == 16 && !floating),
                      floating || d.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
                      d.mBytesPerFrame == width * (planar ? 1 : 2) else { return }
                p.pointee.state.pointee = Slot(width: width, planar: planar, floating: floating)
            }, unprepare: nil, process: { tap, requested, _, list, count, flags in
                var range = CMTimeRange.invalid
                // Always forward the player's frames and stream flags untouched, including on cancellation.
                count.pointee = 0
                flags.pointee = 0
                let status = MTAudioProcessingTapGetSourceAudio(tap, requested, list, flags, &range, count)
                let p = MTAudioProcessingTapGetStorage(tap).assumingMemoryBound(to: Storage.self)
                let state = p.pointee.state
                guard status == noErr else { count.pointee = 0; state.pointee.gap = true; return }
                guard !p.pointee.stopped.load(ordering: .acquiring) else { return }
                let n = count.pointee
                let head = p.pointee.head.load(ordering: .relaxed)
                let used = head &- p.pointee.tail.load(ordering: .acquiring)
                var info = state.pointee
                state.pointee.gap = true
                guard n > 0, n <= MixTapRing.frames, info.width > 0, used < MixTapRing.capacity,
                      range.start.timescale > 0, range.start.flags.contains(.valid) else { return }
                let buffers = UnsafeMutableAudioBufferListPointer(list)
                let planes = info.planar ? 2 : 1
                guard buffers.count == planes else { return }
                let i = Int(head) % MixTapRing.capacity
                let size = n * info.width * (info.planar ? 1 : 2)
                for plane in 0..<planes {
                    guard let src = buffers[plane].mData, buffers[plane].mDataByteSize >= size else { return }
                    memcpy(p.pointee.bytes + i * MixTapRing.stride + plane * size, src, size)
                }
                info.time = range.start
                info.count = n
                info.gap = info.gap || flags.pointee & kMTAudioProcessingTapFlag_StartOfStream != 0
                p.pointee.slots[i] = info
                state.pointee.gap = false
                p.pointee.head.store(head &+ 1, ordering: .releasing)
            })
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreateWithPreferredFormat(kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PreEffects, format.formatDescription, &tap)
        return status == noErr ? tap : nil
    }

    func next(timebase: CMTimebase?) async -> PlaybackHapticPCM? {
        var skipped = false
        while !Task.isCancelled && !memory.pointee.stopped.load(ordering: .acquiring) {
            let tail = memory.pointee.tail.load(ordering: .relaxed)
            guard tail != memory.pointee.head.load(ordering: .acquiring) else {
                do { try await Task.sleep(for: .milliseconds(5)) } catch { return nil }
                continue
            }
            defer { memory.pointee.tail.store(tail &+ 1, ordering: .releasing) }
            let i = Int(tail) % MixTapRing.capacity
            let info = memory.pointee.slots[i]
            let src = memory.pointee.bytes + i * MixTapRing.stride
            let pts = info.time.seconds
            // Tap timestamps and item time share the current HLS epoch. The
            // server's changing movie-to-item offset must never be added here.
            if let timebase, !PlayerItemHapticMix.accepts(timestamp: pts, frames: info.count,
                                                         itemTime: CMTimebaseGetTime(timebase).seconds) {
                skipped = true
                continue
            }
            guard pts.isFinite, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(info.count)),
                  let dst = pcm.floatChannelData else { continue }
            pcm.frameLength = UInt32(info.count)
            for c in 0..<2 {
                if info.floating && info.planar {
                    let size = info.count * MemoryLayout<Float>.size
                    memcpy(dst[c], src + c * size, size)
                    continue
                }
                for f in 0..<info.count {
                    let index = info.planar ? c * info.count + f : f * 2 + c
                    if info.floating { dst[c][f] = src.load(fromByteOffset: index * 4, as: Float.self) }
                    else if info.width == 2 { dst[c][f] = Float(src.load(fromByteOffset: index * 2, as: Int16.self)) / 32768 }
                    else { dst[c][f] = Float(src.load(fromByteOffset: index * 4, as: Int32.self)) / 2147483648 }
                }
            }
            guard !Task.isCancelled, !memory.pointee.stopped.load(ordering: .acquiring) else { return nil }
            return PlaybackHapticPCM(buffer: pcm, timestamp: pts, discontinuity: info.gap || skipped)
        }
        return nil
    }
}
