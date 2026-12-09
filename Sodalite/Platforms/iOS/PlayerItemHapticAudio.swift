import AVFoundation

nonisolated struct PlaybackHapticPCM: @unchecked Sendable {
    // Both producers hand each buffer to one consumer and leave it unchanged afterwards.
    let buffer: AVAudioPCMBuffer
    let timestamp: Double
    let discontinuity: Bool

    var endTime: Double? {
        guard timestamp.isFinite, buffer.frameLength > 0,
              buffer.format.sampleRate == Double(PlaybackHapticAnalysis.sampleRate),
              buffer.format.channelCount == 1, buffer.floatChannelData != nil else { return nil }
        return timestamp + Double(buffer.frameLength) / buffer.format.sampleRate
    }
}

/// One output for the lifetime of an already playing HLS item.
@available(iOS 27, *)
@MainActor
final class PlayerItemHapticAudio {
    let output: AVPlayerItemSampleBufferOutput
    private let timebase: CMTimebase

    init(timebase: CMTimebase) {
        self.timebase = timebase
        let configuration = AVPlayerItemSampleBufferOutputAudioConfiguration()
        configuration.requestedAudioFormat = PCMConverter.analysisFormat.formatDescription
        output = AVPlayerItemSampleBufferOutput(configuration: configuration)
        output.suppressesPlayerRendering = false
    }

    var samples: AsyncStream<PlaybackHapticPCM> {
        let reader = Reader(output: output, timebase: timebase)
        return AsyncStream(unfolding: { await reader.nextSample() })
    }

    // The background analysis task owns this reader and its PCM converter exclusively.
    private nonisolated final class Reader: @unchecked Sendable {
        private static let lookAhead = 2.5
        private let output: AVPlayerItemSampleBufferOutput
        private let timebase: CMTimebase
        private let converter = PCMConverter()
        private var decodedUntil: Double?
        private var discontinuity = true

        init(output: AVPlayerItemSampleBufferOutput, timebase: CMTimebase) {
            self.output = output
            self.timebase = timebase
        }

        func nextSample() async -> PlaybackHapticPCM? {
            while await waitForPlayback() {
                // The async Apple pull binds the output to one task. The nonblocking pull
                // lets us release the worker when suspended and reuse the same item output.
                guard let next = output.nextAvailableSampleBuffer() else {
                    do { try await Task.sleep(for: .milliseconds(30), tolerance: .milliseconds(5)) }
                    catch { return nil }
                    continue
                }
                // A sequence can start with an empty marker. Carry the boundary to the next PCM.
                discontinuity = discontinuity || next.sequenceWasRestarted
                guard let sample = next.sampleBuffer.withUnsafeSampleBuffer({
                    converter.read($0, discontinuity: discontinuity)
                }) else { continue }
                let position = CMTimebaseGetTime(timebase).seconds
                // Drop old preroll and buffers from beyond a backward seek's new playback window.
                guard let endTime = sample.endTime, endTime >= position - 0.25,
                      sample.timestamp <= position + Self.lookAhead + 0.5 else {
                    discontinuity = true
                    continue
                }
                decodedUntil = endTime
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
        static var analysisFormat: AVAudioFormat {
            AVAudioFormat(standardFormatWithSampleRate: Double(PlaybackHapticAnalysis.sampleRate), channels: 1)!
        }
        private let format = PCMConverter.analysisFormat
        private var converter: AVAudioConverter?

        func read(_ sample: CMSampleBuffer, discontinuity: Bool) -> PlaybackHapticPCM? {
            let timestamp = CMSampleBufferGetOutputPresentationTimeStamp(sample).seconds
            guard timestamp.isFinite, let buffer = convert(sample) else { return nil }
            return PlaybackHapticPCM(buffer: buffer, timestamp: timestamp, discontinuity: discontinuity)
        }

        private func convert(_ sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
            let count = CMSampleBufferGetNumSamples(sample)
            guard count > 0, count <= PlaybackHapticAnalysis.sampleRate * 2,
                  let description = CMSampleBufferGetFormatDescription(sample),
                  CMFormatDescriptionGetMediaSubType(description) == kAudioFormatLinearPCM,
                  let source = AVAudioFormat(formatDescription: description),
                  source.sampleRate == format.sampleRate, source.channelCount == format.channelCount,
                  let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(count))
            else { return nil }

            input.frameLength = AVAudioFrameCount(count)
            let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sample, at: 0, frameCount: Int32(count), into: input.mutableAudioBufferList)
            guard status == noErr else { return nil }
            if input.floatChannelData != nil { return input }

            if converter?.inputFormat != source {
                converter = AVAudioConverter(from: source, to: format)
            }
            guard let converter, let result = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: input.frameLength)
            else { return nil }
            do {
                try converter.convert(to: result, from: input)
                return result
            } catch {
                return nil
            }
        }
    }
}
