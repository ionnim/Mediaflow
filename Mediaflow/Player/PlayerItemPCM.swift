import AVFoundation
import AudioToolbox
import MediaToolbox
import Synchronization

nonisolated struct PlaybackHapticPCM: @unchecked Sendable {
    // Buffers are immutable after delivery and can be shared by independent readers.
    let buffer: AVAudioPCMBuffer
    let timestamp: Double
    let discontinuity: Bool

    var endTime: Double? {
        guard timestamp.isFinite, buffer.frameLength > 0,
              buffer.format.sampleRate == Double(48_000),
              (1...8).contains(buffer.format.channelCount), !buffer.format.isInterleaved,
              buffer.floatChannelData != nil else { return nil }
        return timestamp + Double(buffer.frameLength) / buffer.format.sampleRate
    }
}

/// One output for the lifetime of an already playing HLS item.
@available(iOS 27, tvOS 27, macOS 27, *)
@MainActor
final class PlayerItemHapticAudio {
    let output: AVPlayerItemSampleBufferOutput
    private let format: AVAudioFormat
    #if DEBUG
    var probe: (@Sendable ([String: String]) -> Void)?
    #endif

    init(format: AVAudioFormat) {
        self.format = format
        let configuration = AVPlayerItemSampleBufferOutputAudioConfiguration()
        configuration.requestedAudioFormat = format.formatDescription
        output = AVPlayerItemSampleBufferOutput(configuration: configuration)
        output.suppressesPlayerRendering = false
    }

    func samples(timebase: CMTimebase, sourceTime: @escaping @Sendable (Double) -> Double?) -> AsyncStream<PlaybackHapticPCM> {
        let reader = Reader(output: output, timebase: timebase, format: format)
        #if DEBUG
        reader.probe = probe
        #endif
        return AsyncStream(unfolding: {
            while let sample = await reader.nextSample() {
                if let time = sourceTime(sample.timestamp) {
                    return PlaybackHapticPCM(buffer: sample.buffer, timestamp: time, discontinuity: sample.discontinuity)
                }
            }
            return nil
        })
    }

    // The background analysis task owns this reader and its PCM converter exclusively.
    private nonisolated final class Reader: @unchecked Sendable {
        private static let lookAhead = 5.0
        #if DEBUG
        var probe: (@Sendable ([String: String]) -> Void)?
        private var sampled = Set<String>()
        private func note(_ stage: String, _ pts: Double? = nil, _ count: UInt32? = nil) {
            guard let probe, sampled.insert(stage).inserted else { return }
            let now = CMTimebaseGetTime(timebase).seconds
            var row = ["type": "nativeRead", "stage": stage, "item": String(now),
                       "rate": String(CMTimebaseGetEffectiveRate(timebase))]
            if let pts { row["samplePTS"] = String(pts) }
            if let count { row["channels"] = String(count) }
            probe(row)
        }
        #endif
        private let output: AVPlayerItemSampleBufferOutput
        private let timebase: CMTimebase
        private let converter: PCMConverter
        private var decodedUntil: Double?
        private var discontinuity = true

        init(output: AVPlayerItemSampleBufferOutput, timebase: CMTimebase, format: AVAudioFormat) {
            self.output = output
            self.timebase = timebase
            converter = PCMConverter(format: format)
        }

        func nextSample() async -> PlaybackHapticPCM? {
            while await waitForPlayback() {
                // The async Apple pull binds the output to one task. The nonblocking pull
                // lets us release the worker when suspended and reuse the same item output.
                guard let next = output.nextAvailableSampleBuffer() else {
                    #if DEBUG
                    note("empty")
                    #endif
                    do { try await Task.sleep(for: .milliseconds(30), tolerance: .milliseconds(5)) }
                    catch { return nil }
                    continue
                }
                // A sequence can start with an empty marker. Carry the boundary to the next PCM.
                discontinuity = discontinuity || next.sequenceWasRestarted
                guard let sample = next.sampleBuffer.withUnsafeSampleBuffer({ raw in
                    #if DEBUG
                    if probe != nil, CMSampleBufferGetNumSamples(raw) == 0 {
                        note("marker")
                    } else if probe != nil, !sampled.contains("received") {
                        let channels = CMSampleBufferGetFormatDescription(raw)
                            .flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mChannelsPerFrame }
                        note("received", CMSampleBufferGetOutputPresentationTimeStamp(raw).seconds, channels)
                    }
                    #endif
                    let converted = converter.read(raw, discontinuity: discontinuity)
                    #if DEBUG
                    if converted == nil, probe != nil, CMSampleBufferGetNumSamples(raw) > 0 {
                        note("rejected", CMSampleBufferGetOutputPresentationTimeStamp(raw).seconds)
                    }
                    #endif
                    return converted
                }) else { continue }
                let position = CMTimebaseGetTime(timebase).seconds
                // Drop old preroll and buffers from beyond a backward seek's new playback window.
                guard let endTime = sample.endTime, endTime >= position - 0.25,
                      sample.timestamp <= position + Self.lookAhead + 0.5 else {
                    #if DEBUG
                    note("outside", sample.timestamp)
                    #endif
                    discontinuity = true
                    continue
                }
                decodedUntil = endTime
                #if DEBUG
                note("converted", sample.timestamp, sample.buffer.format.channelCount)
                #endif
                discontinuity = false
                return sample
            }
            return nil
        }

        private func waitForPlayback() async -> Bool {
            // The classifier needs a one-second window. Pace reads against the same
            // timebase used for playback and leave longer buffering to AVPlayer.
            while !Task.isCancelled {
                let position = CMTimebaseGetTime(timebase).seconds
                let rate = CMTimebaseGetEffectiveRate(timebase)
                let excess = (decodedUntil ?? position) - position - Self.lookAhead
                if rate > 0, position.isFinite, excess <= 0 { return true }
                let delay = rate > 0 && excess.isFinite ? min(0.25, max(0.01, excess / rate)) : 0.1
                do { try await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(5)) }
                catch { return false }
            }
            return false
        }
    }

    /// AVFoundation can choose a different PCM numeric type even for the requested sample rate
    /// and channel count. Keep the analyzer's Float32 input and preserve the original frame count.
    nonisolated final class PCMConverter {
        static func analysisFormat(channelCount: Int, layout: AVAudioChannelLayout? = nil,
                                   codec: AudioFormatID? = nil) -> AVAudioFormat {
            let rate = Double(48_000)
            if let layout, (2...8).contains(layout.channelCount), Int(layout.channelCount) == channelCount {
                return AVAudioFormat(standardFormatWithSampleRate: rate, channelLayout: layout)
            }
            // HLS PCM preserves the decoder order. Import the encoded track layout
            // or use the known codec order before attributing energy to a speaker.
            let tag: AudioChannelLayoutTag? = switch (channelCount, codec) {
            case (6, kAudioFormatMPEG4AAC), (6, kAudioFormatMPEG4AAC_HE), (6, kAudioFormatMPEG4AAC_HE_V2):
                kAudioChannelLayoutTag_AAC_5_1
            case (6, kAudioFormatEnhancedAC3), (6, kAudioFormatAC3):
                kAudioChannelLayoutTag_MPEG_5_1_C
            default: nil
            }
            if let tag, let layout = AVAudioChannelLayout(layoutTag: tag) {
                return AVAudioFormat(standardFormatWithSampleRate: rate, channelLayout: layout)
            }
            return AVAudioFormat(standardFormatWithSampleRate: rate, channels: channelCount == 1 ? 1 : 2)!
        }
        private let format: AVAudioFormat
        private var converter: AVAudioConverter?

        init(format: AVAudioFormat = PCMConverter.analysisFormat(channelCount: 1)) {
            self.format = format
        }

        func read(_ sample: CMSampleBuffer, discontinuity: Bool) -> PlaybackHapticPCM? {
            let timestamp = CMSampleBufferGetOutputPresentationTimeStamp(sample).seconds
            guard timestamp.isFinite, let buffer = convert(sample) else { return nil }
            return PlaybackHapticPCM(buffer: buffer, timestamp: timestamp, discontinuity: discontinuity)
        }

        private func convert(_ sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
            let count = CMSampleBufferGetNumSamples(sample)
            guard count > 0, count <= 48_000 * 2,
                  let description = CMSampleBufferGetFormatDescription(sample),
                  CMFormatDescriptionGetMediaSubType(description) == kAudioFormatLinearPCM,
                  let source = sourceFormat(for: description),
                  source.sampleRate == format.sampleRate, source.channelCount == format.channelCount,
                  let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(count))
            else { return nil }

            input.frameLength = AVAudioFrameCount(count)
            let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sample, at: 0, frameCount: Int32(count), into: input.mutableAudioBufferList)
            guard status == noErr else { return nil }
            if input.floatChannelData != nil, !source.isInterleaved,
               source.channelCount <= 2 || source.channelLayout != nil { return input }

            if converter?.inputFormat != source {
                let planar = Self.analysisFormat(channelCount: Int(source.channelCount),
                                                 layout: source.channelLayout ?? format.channelLayout)
                converter = AVAudioConverter(from: source, to: planar)
            }
            guard let converter, let result = AVAudioPCMBuffer(pcmFormat: converter.outputFormat,
                                                               frameCapacity: input.frameLength)
            else { return nil }
            do {
                try converter.convert(to: result, from: input)
                return result
            } catch {
                return nil
            }
        }

        private func sourceFormat(for description: CMFormatDescription) -> AVAudioFormat? {
            if let source = AVAudioFormat(formatDescription: description),
               source.channelCount <= 2 || source.channelLayout != nil { return source }
            guard var asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                  let layout = format.channelLayout, asbd.mChannelsPerFrame == layout.channelCount else { return nil }
            return AVAudioFormat(streamDescription: &asbd, channelLayout: layout)
        }
    }
}
