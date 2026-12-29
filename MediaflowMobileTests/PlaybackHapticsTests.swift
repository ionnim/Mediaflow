import AVFoundation
import CoreHaptics
import Foundation
import SoundAnalysis
import Testing
import Synchronization
import UIKit
@testable import Mediaflow

@MainActor
struct PlaybackHapticsTests {
    @Test func motionAt100HzMeasuresAnIsolatedCommandEvenWhenAnalysisPredatesCapture() throws {
        var trace = PlaybackHapticTimingTrace()
        trace.schedule(.init(sourceTime: 150, kind: .impact, intensity: 0.8), expectedAt: 100, scheduledAt: 100.005)
        let samples = (0...35).map { index -> PlaybackHapticTimingTrace.MotionSample in
            let amplitude = (22...25).contains(index) ? 0.005 : 0.0004
            return .init(time: 99.8 + Double(index) / 100, x: index.isMultiple(of: 2) ? amplitude : -amplitude, y: 0, z: 1)
        }
        let report = trace.report(samples: samples)
        #expect(report.eligibleCount == 1 && report.measuredCount == 1 && report.recognizedCount == 0)
        let delay = try #require(report.motorOffset)
        let threshold = try #require(report.motion.threshold)
        #expect(abs(delay - 0.020) < 0.001)
        #expect(threshold < 0.005)
        #if DEBUG
        let bins = try #require(report.rows.first?.motion?.energyBins)
        #expect(bins.count == 18 && bins[9] > bins[7])
        #expect(trace.report(samples: samples, sensorIssue: "audible").rows.first?.motion?.energyBins == [])
        #endif
        #expect(trace.report(samples: samples, sensorIssue: "audible").measuredCount == 0)
        let gap = trace.report(samples: samples.filter { $0.time < 100 || $0.time > 100.03 })
        #expect(gap.rows.first?.motion?.reason == "sampleGap" && gap.eligibleCount == 0)
    }

    @Test func motionRejectsSensorGlitchesDriftAndNoisyBaselines() {
        var trace = PlaybackHapticTimingTrace()
        trace.schedule(.init(sourceTime: 150, kind: .impact, intensity: 0.8), expectedAt: 100, scheduledAt: 100)
        func check(_ reason: String, _ acceleration: (Int) -> Double) {
            let samples = (0...35).map { index in
                PlaybackHapticTimingTrace.MotionSample(time: 99.8 + Double(index) / 100, x: acceleration(index), y: 0, z: 1)
            }
            let report = trace.report(samples: samples)
            #expect(report.rows.first?.motion?.reason == reason)
            #expect(report.motorOffset == nil)
        }
        check("belowThreshold") { _ in 0 }
        check("unconfirmed") { $0 == 23 ? 0.08 : 0 }
        check("unconfirmed") { Double(max(0, $0 - 21)) * 0.012 }
        check("noisyBaseline") { $0.isMultiple(of: 2) ? 0.03 : -0.03 }
    }

    @Test func preferencesDefaultOffAndMediumAndPersistAcrossProfiles() throws {
        let suite = "playbackHaptics.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let device = DevicePreferences(store: defaults)
        let first = PlaybackPreferences(store: defaults, scope: "first", device: device)
        let second = PlaybackPreferences(store: defaults, scope: "second", device: device)
        #expect(!first.device.playbackHapticsEnabled)
        #expect(first.device.playbackHapticsStrength == .medium)
        first.device.playbackHapticsEnabled = true
        first.device.playbackHapticsStrength = .strong
        #expect(second.device.playbackHapticsEnabled)
        #expect(second.device.playbackHapticsStrength == .strong)
        #expect(DevicePreferences(store: defaults).playbackHapticsEnabled)
        #expect(DevicePreferences(store: defaults).playbackHapticsStrength == .strong)
        second.device.playbackHapticsEnabled = false
        #expect(!DevicePreferences(store: defaults).playbackHapticsEnabled)
        #expect(DevicePreferences(store: defaults).playbackHapticsStrength == .strong)
        defaults.removePersistentDomain(forName: suite)
        device.reloadFromStore()
        #expect(device.playbackHapticsStrength == .medium)
    }

    @Test func vibrationSymbolIsAvailable() {
        #expect(UIImage(systemName: PlaybackHaptics.symbol) != nil)
    }

    @available(iOS 27, *)
    @Test func hlsRenderTapRejectsPreviousSeekEpochOnEitherSideOfItemClock() {
        typealias Mix = PlayerItemHapticMix
        #expect(Mix.accepts(timestamp: 800.35, frames: 4096, itemTime: 800))
        #expect(Mix.accepts(timestamp: 799.9, frames: 4096, itemTime: 800))
        #expect(!Mix.accepts(timestamp: 800.35, frames: 4096, itemTime: 804))
        #expect(!Mix.accepts(timestamp: 800.35, frames: 4096, itemTime: 797))
        #expect(!Mix.accepts(timestamp: .nan, frames: 4096, itemTime: 800))
    }

    @Test func quarterSecondUpdatesRenderOnlyNewEngineFrames() throws {
        var engine = PlaybackHapticAnalysis.EngineBed()
        let frames: [PlaybackHapticAnalysis.Frame] = (0..<250).map { index in
            let t = Double(index) * 0.005
            return .init(time: t, sourceTime: 12 + t, level: 0.25, bass: 0.18, treble: 0.04,
                         levelBed: 0.1, bassBed: 0.05, trebleBed: 0.02, edge: 1)
        }
        let first = engine.events(frames: frames, in: 0..<1, confidence: 0.95, background: 0, rate: 1)
        let second = engine.events(frames: frames, in: 0.25..<1.25, confidence: 0.95, background: 0, rate: 1)
        #expect(first.count == 4 && second.count == 1)
        let start = try #require(first.first?.sourceTime)
        let next = try #require(second.first?.sourceTime)
        #expect(abs(next - start - 1) < 0.001)
        var timeline = PlaybackHapticTimeline()
        timeline.enqueue(second, generation: timeline.generation, sourceTime: start + 1.25 - 0.39, rate: 1)
        guard case .wait(_, let delay) = timeline.next(sourceTime: start + 1.25 - 0.39, rate: 1) else {
            Issue.record("The new engine block should be ready ahead of playback")
            return
        }
        #expect(abs(delay - 0.06) < 0.001)
    }

    @available(iOS 27, *)
    @Test func transcodeRetainsOneMixAcrossReaderRestartsAndRemovesItsOwnTap() throws {
        let item = AVPlayerItem(asset: AVMutableComposition())
        let mix = try #require(PlayerItemHapticMix(item: item))
        let tap = try #require(item.audioMix?.inputParameters.first?.audioTapProcessor)
        #expect(PlayerItemHapticMix(item: item) == nil)
        for state in [PlaybackHapticStatus.buffering, .seeking, .paused, .preparing] {
            #expect(state.keepsItemAudioAttached)
            _ = mix.samples()
            #expect(item.audioMix?.inputParameters.first?.audioTapProcessor === tap)
        }
        #expect(!PlaybackHapticStatus.off.keepsItemAudioAttached)
        mix.detach()
        #expect(item.audioMix == nil)
        mix.detach()
        #expect(item.audioMix == nil)
    }

    @available(iOS 27, *)
    @Test func transcodeLeavesAnotherAudioMixUntouched() throws {
        let item = AVPlayerItem(asset: AVMutableComposition())
        let mix = try #require(PlayerItemHapticMix(item: item))
        let replacement = AVMutableAudioMix()
        replacement.inputParameters = [AVMutableAudioMixInputParameters()]
        item.audioMix = replacement
        mix.detach()
        #expect(item.audioMix?.inputParameters.count == 1)
        #expect(item.audioMix?.inputParameters.first?.audioTapProcessor == nil)
        #expect(PlayerItemHapticMix(item: item) == nil)
    }

    @available(iOS 27, *)
    @Test func hlsOutputUsesPresentationTimeAndConvertsIntegerPCM() throws {
        let rate = Double(PlaybackHapticAnalysis.sampleRate)
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate,
                                               channels: 1, interleaved: true))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3))
        input.frameLength = 3
        let samples = try #require(input.int16ChannelData?[0])
        samples[0] = 16_384
        samples[1] = -16_384
        samples[2] = 0
        let block = CMMutableDataBlockBuffer(copying: input.audioBufferList)
        let audio = try block.withUnsafeBlockBuffer { blockBuffer in
            var result: CMSampleBuffer?
            let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, formatDescription: format.formatDescription,
                sampleCount: 3, presentationTimeStamp: CMTime(seconds: 9, preferredTimescale: 48_000),
                packetDescriptions: nil, sampleBufferOut: &result)
            #expect(status == noErr)
            let sample = try #require(result)
            let outputTime = CMTime(seconds: 12.5, preferredTimescale: 48_000)
            #expect(CMSampleBufferSetOutputPresentationTimeStamp(sample, newValue: outputTime) == noErr)
            return try #require(PlayerItemHapticAudio.PCMConverter().read(sample, discontinuity: true))
        }
        let pcm = try #require(audio.buffer.floatChannelData?[0])
        #expect(audio.timestamp == 12.5)
        #expect(audio.discontinuity)
        #expect(audio.buffer.frameLength == 3)
        #expect(abs(pcm[0] - 0.5) < 0.001)
        #expect(abs(pcm[1] + 0.5) < 0.001)
        #expect(abs((audio.endTime ?? 0) - (12.5 + 3 / rate)) < 0.000_001)
    }

    @available(iOS 27, *)
    @Test func hlsFormatUsesTheAACAndDolbyDecoderOrders() {
        typealias PCM = PlayerItemHapticAudio.PCMConverter
        let aac = PCM.analysisFormat(channelCount: 6, codec: kAudioFormatMPEG4AAC)
        let dolby = PCM.analysisFormat(channelCount: 6, codec: kAudioFormatEnhancedAC3)
        let aacChannels = PlaybackHapticAnalysis.ChannelGroups(format: aac)
        let dolbyChannels = PlaybackHapticAnalysis.ChannelGroups(format: dolby)
        #expect(aacChannels.left == [1, 3])
        #expect(dolbyChannels.left == [0, 3])
        #expect(aacChannels.lfe == [5])
        #expect(dolbyChannels.lfe == [5])
        #expect(PCM.analysisFormat(channelCount: 6).channelCount == 2)
    }

    @available(iOS 27, *)
    @Test func hlsPCMRetainsSurroundChannelsAndMeasuresLFEAndDirection() throws {
        let rate = Double(PlaybackHapticAnalysis.sampleRate)
        let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                   interleaved: true, channelLayout: layout)
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2_400))
        input.frameLength = 2_400
        let packed = try #require(input.floatChannelData?[0])
        for index in 0..<Int(input.frameLength) {
            for channel in 0..<6 { packed[index * 6 + channel] = 0 }
            packed[index * 6] = 0.36 * Float(sin(2 * .pi * 105 * Double(index) / rate))
            packed[index * 6 + 3] = 0.55 * Float(sin(2 * .pi * 56 * Double(index) / rate))
        }
        let block = CMMutableDataBlockBuffer(copying: input.audioBufferList)
        let converted = try block.withUnsafeBlockBuffer { blockBuffer in
            var sample: CMSampleBuffer?
            let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, formatDescription: input.format.formatDescription,
                sampleCount: Int(input.frameLength), presentationTimeStamp: CMTime(seconds: 9, preferredTimescale: 48_000),
                packetDescriptions: nil, sampleBufferOut: &sample)
            #expect(status == noErr)
            let pcmFormat = PlayerItemHapticAudio.PCMConverter.analysisFormat(channelCount: 6, layout: layout)
            let sampleBuffer = try #require(sample)
            return try #require(PlayerItemHapticAudio.PCMConverter(format: pcmFormat)
                .read(sampleBuffer, discontinuity: false))
        }
        #expect(converted.buffer.format.channelCount == 6)
        #expect(!converted.buffer.format.isInterleaved)
        let pointers = try #require(converted.buffer.floatChannelData)
        let groups = PlaybackHapticAnalysis.ChannelGroups(format: converted.buffer.format)
        let mono = try groups.mono(converted.buffer, samples: pointers)
        var envelope = PlaybackHapticAnalysis.AudioEnvelope()
        envelope.append(samples: UnsafeBufferPointer(start: mono.floatChannelData?[0], count: Int(mono.frameLength)),
                        sourceTime: 9, spatialSamples: pointers, channels: groups)
        let frame = try #require(envelope.frames.last)
        #expect(abs(frame.sourceTime - 9.045) < 0.000_1)
        #expect((frame.pan(for: .bassRise) ?? 0) < -0.75)
        #expect(frame.effectsBass > frame.bass)
        #expect((frame.spatial?.lfe ?? 0) > 0.25)
    }

    @Test func originalPatternsKeepTheirDuration() throws {
        let durations: [(PlaybackHapticEvent.Kind, Double)] = [
            (.impact, 0), (.crack, 0), (.shatter, 0.135), (.blast, 0.36),
            (.vehicle, 0.31), (.engine, 0.38), (.skid, 0.23)
        ]
        for (kind, duration) in durations {
            let event = PlaybackHapticEvent(sourceTime: 0, kind: kind, intensity: 0.6)
            let normal = try PlaybackHapticPattern.make(for: event, rate: 1)
            let fast = try PlaybackHapticPattern.make(for: event, rate: 2)
            #expect(abs(normal.duration - duration) < 0.001)
            #expect(abs(fast.duration - duration / 2) < 0.001)
        }
    }

    @Test func addedPatternsMatchAvailableLabelsAndHaveDistinctBoundedEffects() throws {
        let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        let labels = PlaybackHapticAnalysis.supportedLabels(in: request.knownClassifications)
        #expect(PlaybackHapticEvent.Kind.allCases.count == 51)
        #expect(labels.count == 66)
        for sound in PlaybackHapticSound.allCases {
            #expect(labels[sound.rawValue] == .sound(sound))
        }

        var patterns: [NSDictionary] = []
        for kind in PlaybackHapticEvent.Kind.allCases {
            let event = PlaybackHapticEvent(sourceTime: 0, kind: kind, intensity: 0.6)
            let normal = try PlaybackHapticPattern.make(for: event, rate: 1)
            let fast = try PlaybackHapticPattern.make(for: event, rate: 2)
            let slow = try PlaybackHapticPattern.make(for: event, rate: 0.5)
            let signature = try NSDictionary(dictionary: normal.exportDictionary())
            #expect(!patterns.contains(signature), "Duplicate pattern for \(kind)")
            #expect(abs(fast.duration - normal.duration / 2) < 0.001)
            #expect(slow.duration <= 0.421)
            patterns.append(signature)
        }
    }

    @Test func vibrationStrengthScalesTheFormerMediumLevelWithinMotorRange() {
        #expect(abs(PlaybackHapticStrength.weak.intensity(for: 0.6) - 0.33) < 0.001)
        #expect(PlaybackHapticStrength.medium.intensity(for: 0.6) == 0.6)
        let strong = (0...100).map { PlaybackHapticStrength.strong.intensity(for: Float($0) / 100) }
        #expect(strong[0] == 0 && strong[100] == 1)
        #expect(abs(strong[50] - 0.675) < 0.001)
        #expect((1...100).allSatisfy { strong[$0] > strong[$0 - 1] })
        #expect((1..<100).allSatisfy { strong[$0] > Float($0) / 100 })
    }

    @Test func distinctiveLabelsRequireMatchingAudioFeatures() {
        let models = ["vehicle_skidding", "engine_accelerating_revving", "glass_breaking"]
        let labels = PlaybackHapticAnalysis.supportedLabels(in: models)
        let candidates = PlaybackHapticAnalysis.classifyWindow([
            (identifier: models[0], confidence: 0.91),
            (identifier: models[1], confidence: 0.76)
        ], labels: labels).matches
        #expect(candidates.map(\.kind) == [.skid, .engine])

        let bass = pcmEnvelope(frequency: 80)
        let treble = pcmEnvelope(frequency: 2_300)
        #expect(PlaybackHapticAnalysis.confirmEvents(matches: candidates, frames: bass).first?.event.kind == .engine)
        #expect(PlaybackHapticAnalysis.confirmEvents(matches: candidates, frames: treble).first?.event.kind == .skid)

        let glass = PlaybackHapticAnalysis.classifyWindow([(identifier: models[2], confidence: 0.9)], labels: labels).matches
        #expect(PlaybackHapticAnalysis.confirmEvents(matches: glass, frames: bass).isEmpty)
        let shatter = PlaybackHapticAnalysis.confirmEvents(matches: glass, frames: treble).first?.event
        #expect(shatter?.kind == .shatter)
        #expect(shatter?.sourceTime == 12.1)
    }

    @Test func backgroundMusicRejectsWeakerEffectLabels() {
        let labels = PlaybackHapticAnalysis.supportedLabels(in: ["thump_thud", "glass_breaking", "engine_starting", "fireworks"])
        let window = PlaybackHapticAnalysis.classifyWindow([
            (identifier: "music", confidence: 0.91),
            (identifier: "glass_breaking", confidence: 0.67),
            (identifier: "engine_starting", confidence: 0.72),
            (identifier: "fireworks", confidence: 0.89)
        ], labels: labels)
        #expect(window.matches.isEmpty)
        #expect(window.backgroundConfidence == 0.91)
    }

    @Test func steadyEngineHoldsAContinuousLayerThatFollowsRevsAndReleases() throws {
        let classified = PlaybackHapticAnalysis.classifyWindow([(identifier: "engine", confidence: 0.86)], labels: [:])
        #expect(classified.engineConfidence == 0.86)
        var engine = PlaybackHapticAnalysis.EngineBed()
        let frames: [PlaybackHapticAnalysis.AudioEnvelope.Frame] = (0..<320).map { index in
            let time = Double(index) * PlaybackHapticAnalysis.AudioEnvelope.frameDuration
            let level = index < 100 ? 0.056 : 0.13
            return .init(time: time, sourceTime: 12 + time, level: level, bass: level * 0.45, treble: level * 0.2,
                         levelBed: level, bassBed: level * 0.45, trebleBed: level * 0.2, edge: 1)
        }
        let racing = engine.events(frames: frames, in: 0..<1, confidence: classified.engineConfidence,
                                   background: 0.2, rate: 1)
        #expect(racing.count == 4)
        let first = try #require(racing.first)
        let last = try #require(racing.last)
        let firstEnd = try #require(engineBedLevels(in: first).last)
        let lastEnd = try #require(engineBedLevels(in: last).last)
        #expect(firstEnd > 0.12 && lastEnd > firstEnd * 2)
        let tail = engine.events(frames: frames, in: 0.5..<1.6, confidence: 0, background: 0.85, rate: 1)
        let next = try #require(tail.first)
        #expect(abs(next.sourceTime - 13) < 0.001)
        #expect(try engineBedLevels(in: next).first == lastEnd)
        #expect(!engine.isPresent)

        var music = PlaybackHapticAnalysis.EngineBed()
        #expect(music.events(frames: frames, in: 0..<1, confidence: 0.53, background: 0.93, rate: 1).isEmpty)
    }

    @Test func timelineKeepsEngineAndIndependentAccentsAtTheirSourceTimes() throws {
        var timeline = PlaybackHapticTimeline()
        let bed = PlaybackHapticEvent(sourceTime: 12, kind: .engine, intensity: 0.32,
                                      shape: .engineBed(duration: 0.25, levels: [0.2, 0.8], sharpness: [0.2, 0.4]))
        let impact = PlaybackHapticEvent(sourceTime: 12.06, kind: .impact, intensity: 0.81, pan: -0.8)
        let glass = PlaybackHapticEvent(sourceTime: 12.07, kind: .shatter, intensity: 0.61, pan: 0.8)
        timeline.enqueue([bed, impact, glass], generation: timeline.generation, sourceTime: 11.9, rate: 1)

        guard case .play(let remnant) = timeline.next(sourceTime: 12.03, rate: 1) else {
            Issue.record("Expected to keep the current portion of the engine layer")
            return
        }
        #expect(remnant.isEngineBed)
        #expect(remnant.sourceTime == 12.03)
        #expect((try engineBedLevels(in: remnant).first ?? 0) > 0.2)
        timeline.removeFirst()
        #expect(timeline.next(sourceTime: 12.03, rate: 1) == .play(impact))
        timeline.removeFirst()
        #expect(timeline.next(sourceTime: 12.04, rate: 1) == .play(glass))
    }

    @Test func foregroundImpactDucksEngineAndOverlappingAccentsPreserveTheRelease() throws {
        let impact = PlaybackHapticEvent(sourceTime: 12, kind: .impact, intensity: 0.84)
        let weaker = PlaybackHapticEvent(sourceTime: 12.1, kind: .shatter, intensity: 0.6)
        let soft = PlaybackHapticEvent(sourceTime: 12, kind: .impact, intensity: 0.46)
        let first = try #require(PlaybackHapticMix.Duck(event: impact, start: 0.10, rate: 1))
        let second = try #require(PlaybackHapticMix.Duck(event: weaker, start: 0.17, rate: 1))
        #expect(PlaybackHapticMix.Duck(event: soft, start: 0.10, rate: 1) == nil)
        let points = PlaybackHapticMix.bedCurve(levels: [0.7, 0.7], duration: 0.40, ducks: [first, second])
        let attack = try #require(points.first { abs($0.time - 0.10) < 0.0001 })
        let overlap = try #require(points.first { abs($0.time - 0.17) < 0.0001 })
        #expect(points.first?.level == 0.7)
        #expect(abs(attack.level - 0.7 * first.minimumGain) < 0.001)
        #expect(abs(overlap.level - 0.7 * min(first.gain(at: 0.17), second.minimumGain)) < 0.001)
        #expect(points.last?.level == 0.7)
        let remaining = PlaybackHapticMix.bedCurve(levels: [0.7, 0.7], duration: 0.40, offset: 0.12, ducks: [first])
        #expect(remaining.first?.time == 0)
        #expect(abs((remaining.first?.level ?? 0) - 0.7 * first.minimumGain) < 0.001)

        let burst = PlaybackHapticEvent(sourceTime: 12, kind: .crack, intensity: 0.87,
                                        shape: .strikes([.init(offset: 0, level: 1), .init(offset: 0.18, level: 0.7)]))
        let burstDuck = try #require(PlaybackHapticMix.Duck(event: burst, start: 0, rate: 2))
        #expect(burstDuck.gain(at: 0.09) == burstDuck.minimumGain)
        #expect(burstDuck.gain(at: 0.31) == 1)
    }

    @Test func enginePitchTracksAConstantVolumeSweepAndFollowsAGearDrop() throws {
        let rate = Double(PlaybackHapticAnalysis.sampleRate)
        var phase = 0.0
        let samples = (0..<Int(rate * 1.18)).map { sample -> Float in
            let time = Double(sample) / rate
            let frequency = time >= 0.75 ? 166 : min(244, 125 + max(0, time - 0.18) * 215)
            phase += frequency * 2 * .pi / rate
            return Float(0.19 * sin(phase) + 0.059 * sin(2 * phase) + 0.023 * sin(3 * phase))
        }
        var envelope = PlaybackHapticAnalysis.AudioEnvelope()
        samples.withUnsafeBufferPointer { envelope.append(samples: $0, sourceTime: 12) }
        let low = try #require(envelope.pitch.frequency(at: 0.14))
        let high = try #require(envelope.pitch.frequency(at: 0.67))
        let shifted = try #require(envelope.pitch.frequency(at: 0.86))
        #expect(abs(low - 125) < 8)
        #expect(high > low * 1.6)
        #expect(abs(shifted - 166) < 9)

        var engine = PlaybackHapticAnalysis.EngineBed()
        let events = engine.events(frames: envelope.frames, in: 0..<1.15, confidence: 0.91,
                                   background: 0.13, rate: 1, pitch: envelope.pitch)
        func values(at time: Double) throws -> (level: Float, sharpness: Float) {
            let event = try #require(events.last { $0.sourceTime <= time })
            guard case .engineBed(let duration, let levels, let texture) = event.shape else {
                Issue.record("Expected an engine envelope")
                return (0, 0)
            }
            let progress = (time - event.sourceTime) / duration
            return (PlaybackHapticMix.level(in: levels, at: progress), PlaybackHapticMix.level(in: texture, at: progress))
        }
        let shift = try #require(engine.shifts.first)
        #expect(engine.shifts.count == 1)
        #expect((12.74...12.83).contains(shift.sourceTime))
        #expect(shift.kind == .engine && !shift.isEngineBed)
        let before = try values(at: 12.68)
        let after = try values(at: 13.04)
        let dip = try [12.78, 12.81, 12.84].map { try values(at: $0).level }.min() ?? 1
        #expect(before.sharpness > (try values(at: 12.23).sharpness) + 0.10)
        #expect(dip < before.level * 0.7)
        #expect(after.level > dip * 1.4)
    }

    @Test func timingTraceSeparatesEarlyAnalysisFromTheCommandAndMeasuredMovement() throws {
        let hit = PlaybackHapticEvent(sourceTime: 42, kind: .impact, intensity: 0.8)
        let missed = PlaybackHapticEvent(sourceTime: 43, kind: .shatter, intensity: 0.76)
        let samples = (0..<71).map { index -> PlaybackHapticTimingTrace.MotionSample in
            let time = 99.8 + Double(index) * 0.005
            let pulse = (45...52).contains(index) ? (index.isMultiple(of: 2) ? 0.06 : -0.06) : 0
            return .init(time: time, x: pulse, y: 0, z: 1)
        }
        var trace = PlaybackHapticTimingTrace()
        trace.recognize(hit, expectedAt: 100, readyAt: 99.8)
        trace.schedule(hit, expectedAt: 100, scheduledAt: 100.005)
        trace.recognize(missed, expectedAt: 101, readyAt: 101.09)
        let report = trace.report(samples: samples)
        let measured = try #require(report.rows.first)
        #expect(report.recognizedCount == 2 && report.scheduledCount == 1 && report.measuredCount == 1)
        #expect(abs((measured.analysisLead ?? 0) - 0.20) < 0.001)
        #expect(abs((measured.schedulingOffset ?? 0) - 0.005) < 0.001)
        #expect(abs((measured.motorOffset ?? 0) - 0.025) < 0.001)
        #expect(report.rows.last?.schedulingOffset == nil)
        trace.schedule(.init(sourceTime: 42.07, kind: .crack, intensity: 0.8), expectedAt: 100.07, scheduledAt: 100.07)
        #expect(trace.report(samples: samples).measuredCount == 0)
        #expect(trace.report(samples: []).motorOffset == nil)
    }

    @Test func independentEngineAndGlassOnsetsBothSurviveASingleClassifierWindow() throws {
        let matches = [PlaybackHapticAnalysis.SoundMatch(kind: .engine, confidence: 0.93),
                       PlaybackHapticAnalysis.SoundMatch(kind: .shatter, confidence: 0.84)]
        let frames: [PlaybackHapticAnalysis.AudioEnvelope.Frame] = (0..<50).map { index in
            let time = Double(index) * 0.01
            let rev = (9...14).contains(index)
            let glass = index == 33
            let level = rev ? 0.19 : glass ? 0.16 : 0.012
            return .init(time: time, sourceTime: 12 + time, level: level, bass: rev ? 0.12 : 0.006,
                         treble: glass ? 0.10 : 0.009, levelBed: 0.018, bassBed: 0.009, trebleBed: 0.005,
                         edge: glass || index == 9 ? 4 : 1)
        }
        let events = PlaybackHapticAnalysis.confirmEvents(matches: matches, frames: frames, in: 0..<0.5)
        #expect(events.map(\.event.kind) == [.engine, .shatter])
        let attack = try #require(events.last)
        #expect(abs(attack.event.sourceTime - 12.33) < 0.001)
    }

    @Test func verifiedEngineSceneKeepsAStrongLowImpactWithoutACrashLabel() throws {
        let frames: [PlaybackHapticAnalysis.AudioEnvelope.Frame] = (0..<45).map { index in
            let time = Double(index) * 0.01
            let tail = (11...26).contains(index)
            let level = index == 10 ? 0.31 : tail ? 0.17 : 0.072
            return .init(time: time, sourceTime: 12 + time, level: level, bass: level * 0.57,
                         treble: level * 0.18, levelBed: 0.07, bassBed: 0.04, trebleBed: 0.022,
                         edge: index == 10 ? 4.3 : 1)
        }
        let results = PlaybackHapticAnalysis.confirmEvents(matches: [], frames: frames, enginePresent: true)
        let collision = try #require(results.first?.event)
        #expect(collision.kind == .impact)
        #expect(abs(collision.sourceTime - 12.10) < 0.001)
        let pattern = try PlaybackHapticPattern.make(for: collision, rate: 1)
        #expect(pattern.duration > 0.115)
        #expect(PlaybackHapticAnalysis.confirmEvents(matches: [], frames: frames).isEmpty)
        #expect(PlaybackHapticAnalysis.confirmEvents(matches: [], frames: frames, background: 0.9,
                                                    enginePresent: true).isEmpty)
    }

    private func engineBedLevels(in event: PlaybackHapticEvent) throws -> [Float] {
        guard case .engineBed(_, let levels, _) = event.shape else {
            Issue.record("Expected a continuous engine layer")
            return []
        }
        return levels
    }

    @Test func footstepPatternRequiresCadenceAndStartsAtTheFirstStrike() throws {
        let labels = PlaybackHapticAnalysis.supportedLabels(in: ["person_running"])
        let matches = PlaybackHapticAnalysis.classifyWindow([(identifier: "person_running", confidence: 0.92)], labels: labels).matches
        #expect(PlaybackHapticAnalysis.confirmEvents(matches: matches, frames: pcmEnvelope(frequency: 80)).isEmpty)

        let rhythm = pcmEnvelope(frequency: 80, bursts: [4_800..<7_200, 16_800..<19_200])
        let confirmed = try #require(PlaybackHapticAnalysis.confirmEvents(matches: matches, frames: rhythm).first)
        #expect(confirmed.event.kind == .sound(.running))
        #expect(abs(confirmed.event.sourceTime - 12.1) < 0.015)
        guard case .strikes(let strikes) = confirmed.event.shape else {
            Issue.record("Expected the running pattern to use decoded strike times")
            return
        }
        #expect(strikes.count == 2)
        #expect(abs((strikes.last?.offset ?? 0) - 0.25) < 0.015)
    }

    @Test func repeatingTransportLetsOtherSoundsThroughDuringItsCooldown() {
        let labels = PlaybackHapticAnalysis.supportedLabels(in: ["truck", "thump_thud"])
        let matches = PlaybackHapticAnalysis.classifyWindow([
            (identifier: "truck", confidence: 0.94),
            (identifier: "thump_thud", confidence: 0.80)
        ], labels: labels).matches
        let bass = pcmEnvelope(frequency: 80)
        #expect(PlaybackHapticAnalysis.confirmEvents(matches: matches, frames: bass).first?.event.kind == .sound(.truck))
        #expect(PlaybackHapticAnalysis.confirmEvents(matches: matches, frames: bass,
                                                    lastSoundTimes: [.truck: -0.5]).first?.event.kind == .impact)
    }

    @Test func startsAtTheDecodedRiseAndStrengthTracksTheSignal() throws {
        let strongFrames = measuredFrames([0.01, 0.01, 0.045, 0.08, 0.22, 0.11, 0.06, 0.01])
        let certain = [PlaybackHapticAnalysis.SoundMatch(kind: .impact, confidence: 0.96)]
        let uncertain = [PlaybackHapticAnalysis.SoundMatch(kind: .impact, confidence: 0.59)]
        let event = try #require(PlaybackHapticAnalysis.confirmEvents(matches: certain, frames: strongFrames).first?.event)
        #expect(abs(event.sourceTime - 12.02) < 0.001)
        #expect(PlaybackHapticAnalysis.confirmEvents(matches: uncertain, frames: strongFrames).first?.event == event)
        let softFrames = measuredFrames([0.01, 0.01, 0.028, 0.041, 0.064, 0.04, 0.026, 0.01])
        let softer = try #require(PlaybackHapticAnalysis.confirmEvents(matches: certain, frames: softFrames).first?.event)
        #expect(softer.intensity < event.intensity)
    }

    @Test func recentMusicMasksASoftHitAcrossWindows() {
        let matches = [PlaybackHapticAnalysis.SoundMatch(kind: .impact, confidence: 0.72)]
        let soft = measuredFrames([0.01, 0.01, 0.029, 0.020, 0.01])
        let strong = measuredFrames([0.01, 0.01, 0.085, 0.050, 0.01])
        var scene = PlaybackHapticAnalysis.SceneContext()
        _ = scene.update(0.94, at: 1)
        let masked = scene.update(0.01, at: 1.5)
        #expect(PlaybackHapticAnalysis.confirmEvents(matches: matches, frames: soft, background: masked).isEmpty)
        #expect(!PlaybackHapticAnalysis.confirmEvents(matches: matches, frames: strong, background: masked).isEmpty)
        let clearLabel = [PlaybackHapticAnalysis.SoundMatch(kind: .impact, confidence: 0.94)]
        #expect(!PlaybackHapticAnalysis.confirmEvents(matches: clearLabel, frames: soft, background: masked).isEmpty)
        let cleared = scene.update(0.01, at: 3.5)
        #expect(!PlaybackHapticAnalysis.confirmEvents(matches: matches, frames: soft, background: cleared).isEmpty)
    }

    @Test func blastFollowsTheAvailableTailBeyondTheClassificationWindow() throws {
        let attack: [Double] = [0.01, 0.01, 0.045, 0.12, 0.22]
        let longTail = (0..<30).map { 0.16 - Double($0) * 0.003 }
        let matches = [PlaybackHapticAnalysis.SoundMatch(kind: .blast, confidence: 0.92)]
        let short = try #require(PlaybackHapticAnalysis.confirmEvents(matches: matches,
            frames: measuredFrames(attack + [0.034, 0.018] + Array(repeating: 0.01, count: 25)), in: 0..<0.05).first?.event)
        let long = try #require(PlaybackHapticAnalysis.confirmEvents(matches: matches,
            frames: measuredFrames(attack + longTail), in: 0..<0.05).first?.event)
        #expect(short.sourceTime == long.sourceTime)
        let shortPattern = try PlaybackHapticPattern.make(for: short, rate: 1)
        let longPattern = try PlaybackHapticPattern.make(for: long, rate: 1)
        let slowPattern = try PlaybackHapticPattern.make(for: long, rate: 0.5)
        #expect(shortPattern.duration < 0.1)
        #expect(longPattern.duration > 0.3)
        #expect(slowPattern.duration <= 0.421)
    }

    @Test func rapidGunfireKeepsEachPCMOnsetAndAddsAQuietContinuousLayer() throws {
        let matches = [PlaybackHapticAnalysis.SoundMatch(kind: .crack, confidence: 0.93)]
        let onsets = Array(stride(from: 4_800, through: 21_600, by: 2_400))
        let frames = pcmEnvelope(frequency: 3_120, bursts: onsets.map { $0..<($0 + 375) })
        let detections = PlaybackHapticAnalysis.confirmEvents(matches: matches, frames: frames)
        #expect(detections.count == 1)
        let event = try #require(detections.first?.event)
        let strikes = try crackStrikes(in: event)
        #expect(strikes.count == onsets.count)
        for (strike, onset) in zip(strikes, onsets) {
            #expect(abs(event.sourceTime + strike.offset - (12 + Double(onset) / 48_000)) < 0.011)
        }

        let pattern = try PlaybackHapticPattern.make(for: event, rate: 1)
        let dictionary = try pattern.exportDictionary()
        let definitions = try #require(dictionary[.pattern] as? [[String: Any]])
        let events = definitions.compactMap { $0["Event"] as? [String: Any] }
        let taps = events.filter { $0["EventType"] as? String == "HapticTransient" }
        let sustain = events.filter { $0["EventType"] as? String == "HapticContinuous" }
        #expect(taps.count == onsets.count)
        #expect(sustain.count == 1)
        func intensity(_ definition: [String: Any]) -> Double? {
            let parameters = definition["EventParameters"] as? [[String: Any]]
            return parameters?.first { $0["ParameterID"] as? String == "HapticIntensity" }?["ParameterValue"] as? Double
        }
        let base = try #require(sustain.first.flatMap(intensity))
        let softestTap = try #require(taps.compactMap(intensity).min())
        #expect(base > 0 && base < softestTap * 0.33)
        #expect(abs(pattern.duration - (event.lastCrackOffset + PlaybackHapticEvent.crackRelease)) < 0.001)
        #expect(pattern.duration <= PlaybackHapticEvent.maximumPatternDuration)
    }

    @Test func repeatedBrightAttacksCanCutThroughAStrongerEngineLabel() throws {
        let matches = [PlaybackHapticAnalysis.SoundMatch(kind: .engine, confidence: 0.96),
                       PlaybackHapticAnalysis.SoundMatch(kind: .crack, confidence: 0.66)]
        let frames: [PlaybackHapticAnalysis.AudioEnvelope.Frame] = (0..<40).map { index in
            let time = Double(index) * 0.01
            let attack = [6, 12, 18, 24].contains(index)
            return .init(time: time, sourceTime: 12 + time, level: attack ? 0.20 : 0.18, bass: 0.080,
                         treble: attack ? 0.063 : 0.022, levelBed: 0.16, bassBed: 0.035,
                         trebleBed: 0.024, edge: attack ? 1.11 : 1)
        }
        let detected = try #require(PlaybackHapticAnalysis.confirmEvents(matches: matches, frames: frames).first?.event)
        #expect(detected.kind == .crack)
        #expect(try crackStrikes(in: detected).count == 4)
        #expect(abs(detected.sourceTime - 12.06) < 0.001)
        let alsoMusic = PlaybackHapticAnalysis.confirmEvents(matches: matches, frames: frames, background: 0.91)
        #expect(alsoMusic.first?.event.kind == .engine)
    }

    @Test func singleCrackHasNoArtificialEchoAndASecondCloseCrestDoesNotDoubleIt() throws {
        let matches = [PlaybackHapticAnalysis.SoundMatch(kind: .crack, confidence: 0.94)]
        let frames = measuredFrames([0.01, 0.01, 0.041, 0.15, 0.24, 0.20, 0.19, 0.28, 0.18, 0.03])
        let detections = PlaybackHapticAnalysis.confirmEvents(matches: matches, frames: frames)
        #expect(detections.count == 1)
        let event = try #require(detections.first?.event)
        #expect(abs(event.sourceTime - 12.02) < 0.001)
        let strikes = try crackStrikes(in: event)
        #expect(strikes == [.init(offset: 0, level: 1)])
        #expect(try PlaybackHapticPattern.make(for: event, rate: 1).duration == 0)
    }

    @Test func overlappingWindowsKeepLaterAttacksWithoutRepeatingEarlierOnes() throws {
        let matches = [PlaybackHapticAnalysis.SoundMatch(kind: .crack, confidence: 0.93)]
        var levels = Array(repeating: 0.01, count: 60)
        for index in stride(from: 2, through: 50, by: 6) { levels[index] = index == 32 ? 0.082 : 0.23 }
        let frames = measuredFrames(levels)
        let first = PlaybackHapticAnalysis.confirmEvents(matches: matches, frames: frames, in: 0..<0.24)
        let previous = try #require(first.last)
        #expect(try crackStrikes(in: previous.event).count == 4)
        let next = PlaybackHapticAnalysis.confirmEvents(matches: matches, frames: frames, in: 0.12..<0.6,
                                                        after: [.crack: previous])
        let continuation = try #require(next.first?.event)
        #expect(abs(continuation.sourceTime - 12.26) < 0.001)
        let strikes = try crackStrikes(in: continuation)
        #expect(strikes.count == 5)
        #expect(strikes[1].level < strikes[0].level)
    }

    @Test(arguments: [0.5, 1, 2]) func gunfireGroupingFollowsThePlaybackRate(_ rate: Double) throws {
        let matches = [PlaybackHapticAnalysis.SoundMatch(kind: .crack, confidence: 0.92)]
        let framesBetweenShots = Int(8 * rate)
        var levels = Array(repeating: 0.01, count: 2 + framesBetweenShots * 8 + 1)
        for index in stride(from: 2, through: levels.count - 1, by: framesBetweenShots) { levels[index] = 0.21 }
        let detections = PlaybackHapticAnalysis.confirmEvents(matches: matches, frames: measuredFrames(levels), rate: rate)
        #expect(detections.count == 2)
        for detection in detections {
            let strikes = try crackStrikes(in: detection.event)
            #expect(strikes.count == (detection.frameTime < 0.03 ? 5 : 4))
            let pattern = try PlaybackHapticPattern.make(for: detection.event, rate: rate)
            #expect(abs(pattern.duration - (Double(strikes.count - 1) * 0.08 + PlaybackHapticEvent.crackRelease)) < 0.001)
        }
    }

    private func crackStrikes(in event: PlaybackHapticEvent) throws -> [PlaybackHapticEvent.Shape.Strike] {
        let strikes: [PlaybackHapticEvent.Shape.Strike]? = if case .strikes(let strikes) = event.shape { strikes } else { nil }
        return try #require(strikes)
    }

    private func measuredFrames(_ levels: [Double]) -> [PlaybackHapticAnalysis.AudioEnvelope.Frame] {
        levels.enumerated().map { index, level in
            let time = Double(index) * 0.01
            let previous = index > 0 ? levels[index - 1] : 0.012
            return .init(time: time, sourceTime: 12 + time, level: level, bass: level * 0.66,
                         treble: level * 0.18, levelBed: 0.012, bassBed: 0.006, trebleBed: 0.005,
                         edge: level / max(0.012, previous))
        }
    }

    private func pcmEnvelope(frequency: Double, bursts: [Range<Int>] = [4_800..<7_200])
        -> [PlaybackHapticAnalysis.AudioEnvelope.Frame] {
        let rate = Double(PlaybackHapticAnalysis.sampleRate)
        let count = (bursts.last?.upperBound ?? 0) + 2_400
        let samples = (0..<count).map { index -> Float in
            guard bursts.contains(where: { $0.contains(index) }) else { return 0 }
            return Float(0.18 * sin(2 * .pi * frequency * Double(index) / rate))
        }
        var envelope = PlaybackHapticAnalysis.AudioEnvelope()
        samples.withUnsafeBufferPointer { envelope.append(samples: $0, sourceTime: 12) }
        return envelope.frames
    }

    @Test func earlyPcmWaitsForTheSourceClockAtTheCurrentRate() {
        var timeline = PlaybackHapticTimeline()
        let event = PlaybackHapticEvent(sourceTime: 14, kind: .impact, intensity: 0.6)
        timeline.enqueue([event], generation: timeline.generation, sourceTime: 10, rate: 2)
        #expect(timeline.next(sourceTime: 10, rate: 2) ==
                .wait(event, seconds: 2 - PlaybackHapticTimeline.schedulingLead))
        #expect(timeline.next(sourceTime: 14, rate: 0) == nil)
        #expect(timeline.next(sourceTime: 13.9, rate: 2) == .play(event))
        #expect(timeline.next(sourceTime: 14, rate: 2) == .play(event))
        #expect(abs((PlaybackHapticTimeline.startDelay(for: event, sourceTime: 13.9, rate: 2) ?? -1) - 0.05) < 0.001)
        #expect(PlaybackHapticTimeline.startDelay(for: event, sourceTime: 14.2, rate: 2) == nil)
        #expect(PlaybackHapticTimeline.startDelay(for: event, sourceTime: 13.7, rate: 2) == nil)
    }

    @Test func aSeekOrDisableInvalidatesBufferedAndInFlightEvents() {
        var timeline = PlaybackHapticTimeline()
        let retired = timeline.generation
        let event = PlaybackHapticEvent(sourceTime: 14, kind: .impact, intensity: 0.6)
        timeline.enqueue([event], generation: retired, sourceTime: 10, rate: 1)
        timeline.invalidate()
        timeline.enqueue([event], generation: retired, sourceTime: 14, rate: 1)
        #expect(timeline.next(sourceTime: 14, rate: 1) == nil)

        timeline.enqueue([event], generation: timeline.generation, sourceTime: 13, rate: 1)
        #expect(timeline.next(sourceTime: 14, rate: 1) == .play(event))
    }

    @Test func aLateBurstDropsOnlyPastShotsAndTheNextBurstFitsAfterItsTail() throws {
        var timeline = PlaybackHapticTimeline()
        let strikes = [0.0, 0.06, 0.12, 0.18, 0.24].map { PlaybackHapticEvent.Shape.Strike(offset: $0, level: 1) }
        let first = PlaybackHapticEvent(sourceTime: 15, kind: .crack, intensity: 0.66, shape: .strikes(strikes))
        let next = PlaybackHapticEvent(sourceTime: 15.30, kind: .crack, intensity: 0.62)
        timeline.enqueue([first, next], generation: timeline.generation, sourceTime: 14.8, rate: 1)
        guard case .play(let timedBurst) = timeline.next(sourceTime: 15.10, rate: 1) else {
            Issue.record("Expected to keep the shots ahead of the current playhead")
            return
        }
        #expect(abs(timedBurst.sourceTime - 15.12) < 0.001)
        #expect(try crackStrikes(in: timedBurst).count == 3)
        #expect(abs(timedBurst.sourceTime + timedBurst.lastCrackOffset - 15.24) < 0.001)
        timeline.removeFirst()
        #expect(timeline.next(sourceTime: 15.29, rate: 1) == .play(next))
    }

    @Test func movingSourceUsesStereoOrSurroundTravelAndRejectsStationarySwell() throws {
        for depth in [false, true] {
            var frames = sceneFrames(count: 180) { time in
                let height = max(0, 1 - abs(time - 0.44) / 0.34)
                let level = 0.016 + height * 0.20
                return (level, level * 0.42, level * 0.14)
            }
            let matches = [PlaybackHapticAnalysis.SoundMatch(kind: .vehicle, confidence: 0.94)]
            typealias Renderer = PlaybackHapticAnalysis.SceneRenderer
            func pass() -> [PlaybackHapticEvent] {
                Renderer.passBy(frames, pitch: nil, in: 0..<0.90, after: -.infinity,
                                matches: matches, engine: true, rate: 1)
            }
            #expect(pass().isEmpty)
            for i in frames.indices {
                let position = min(1, max(-1, (frames[i].time - 0.44) * 6))
                let pan = depth ? 0 : Float(position)
                frames[i].spatial = .init(pan: pan, bassPan: pan, treblePan: pan, lfe: 0, lfeBed: 0.006,
                                          front: depth ? 0.1 * (1 - position) : 0.1,
                                          surround: depth ? 0.1 * (1 + position) : 0)
            }
            let events = pass()
            #expect(events.count >= 2)
            let first = try #require(events.first)
            let last = try #require(events.last)
            #expect(first.sourceTime < 12.35 && last.sourceTime > 12.4)
            let waves = events.compactMap(contour)
            #expect(waves.allSatisfy { $0.texture == .pass && $0.taps.isEmpty })
            let levels = waves.flatMap(\.levels)
            let highest = try #require(levels.max())
            #expect(highest > 0.87)
            #expect((levels.first ?? 1) < highest * 0.4 && (levels.last ?? 1) == 0)
            #expect(Renderer.passBy(frames, pitch: nil, in: 0.25..<0.90, after: last.sourceTime,
                                    matches: matches, engine: true, rate: 1).isEmpty)
        }
    }

    @Test func monoPassRequiresBothPitchDropAndApproach() {
        var phase = 0.0
        let samples = (0..<48_000).map { index -> Float in
            let time = Double(index) / 48_000
            phase += 2 * .pi * (time < 0.49 ? 210 : 173) / 48_000
            let amplitude = 0.009 + 0.32 * max(0, 1 - abs(time - 0.49) / 0.33)
            return Float(amplitude * sin(phase))
        }
        var audio = PlaybackHapticAnalysis.AudioEnvelope()
        samples.withUnsafeBufferPointer { audio.append(samples: $0, sourceTime: 12) }
        let pass = PlaybackHapticAnalysis.SceneRenderer.passBy(audio.frames, pitch: audio.pitch, in: 0..<1,
            after: -.infinity, matches: [], engine: true, rate: 1)
        #expect(pass.count >= 2)
        #expect(PlaybackHapticAnalysis.SceneRenderer.passBy(audio.frames, pitch: audio.pitch, in: 0..<1,
            after: -.infinity, matches: [], engine: false, rate: 1).isEmpty)
    }

    @Test func samePeakCanFeelMetallicSoftHeavyOrBrittle() throws {
        typealias Texture = PlaybackHapticEvent.Contour.Texture
        let cases: [(PlaybackHapticEvent.Kind, Double, Double, Texture)] = [
            (.impact, 0.06, 0.08, .muted), (.impact, 0.40, 0.08, .body),
            (.impact, 0.36, 0.28, .crush), (.impact, 0.15, 0.38, .metal),
            (.impact, 0.10, 0.68, .scrape), (.shatter, 0.06, 0.76, .glass)
        ]
        var signatures: [NSDictionary] = []
        for (kind, bass, treble, expected) in cases {
            let frames = sceneFrames(count: 100) { time in
                let value = time < 0.05 ? 0.01 : 0.25 * exp(-6 * (time - 0.05))
                return (value, value * bass, value * treble)
            }
            var scene = PlaybackHapticAnalysis.SceneRenderer()
            let events = render(&scene, frames, kind, in: 0..<0.5)
            let first = try #require(events.first)
            let wave = try #require(contour(first))
            #expect(wave.texture == expected)
            #expect(wave.taps.first?.offset == 0)
            #expect(abs(first.sourceTime - 12.05) < 0.001)
            let pattern = try PlaybackHapticPattern.make(for: first, rate: 1)
            let definition = try NSDictionary(dictionary: pattern.exportDictionary())
            #expect(!signatures.contains(definition))
            signatures.append(definition)
        }
    }

    @Test(arguments: [0.5, 1, 2]) func aLongBlastContinuesAcrossOverlappingWindowsAndStopsInSilence(_ rate: Double) throws {
        let frames = sceneFrames(count: 460) { time in
            let peak = time > 0.049 && time < 1.51 ? 0.26 * exp(-0.65 * (time - 0.05)) : 0.008
            return (peak, peak * 0.65, peak * 0.13)
        }
        var scene = PlaybackHapticAnalysis.SceneRenderer()
        var waves = render(&scene, frames, .blast, in: 0..<1, rate: rate)
        let first = try #require(waves.first)
        #expect(abs(first.sourceTime - 12.05) < 0.001)
        for start in [0.5, 1.0, 1.5] {
            waves += render(&scene, frames, nil, in: start..<(start + 1), rate: rate)
        }
        #expect(waves.filter { !$0.isContinuation }.count == 1)
        #expect(waves.compactMap(contour).flatMap(\.taps).count == 1)
        var next = first.sourceTime
        for event in waves {
            let wave = try #require(contour(event))
            let pattern = try PlaybackHapticPattern.make(for: event, rate: rate)
            #expect(wave.texture == .shock)
            #expect(abs(event.sourceTime - next) < 0.001)
            #expect(abs(pattern.duration * rate - wave.duration) < 0.001)
            #expect(pattern.duration <= 0.421)
            #expect(wave.levels.allSatisfy { (0...1).contains($0) })
            next += wave.duration
        }
        #expect((13.50...13.60).contains(next))
    }

    @Test func fadingBlastDoesNotFollowLoudSpeechOrDoubleASeparateOnset() throws {
        let frames = sceneFrames(count: 215) { time in
            let hit = time >= 0.05 && time < 0.07 || time >= 0.16 && time < 0.18
            return (hit ? 0.32 : 0.13, time <= 0.235 ? 0.115 : 0.007, hit ? 0.20 : 0.08)
        }
        let blast = PlaybackHapticAnalysis.Detection(event: .init(sourceTime: 12.05, kind: .blast,
                                                               intensity: 0.78), frameTime: 0.05)
        let glass = PlaybackHapticAnalysis.Detection(event: .init(sourceTime: 12.16, kind: .shatter,
                                                               intensity: 0.67), frameTime: 0.16)
        var scene = PlaybackHapticAnalysis.SceneRenderer()
        let events = scene.render(detections: [blast, glass], bed: [], shifts: [], frames: frames, in: 0..<1,
                                  matches: [], rate: 1, engine: false, background: 0.25, music: 0)
        let waves = events.filter { $0.kind == .blast }.compactMap(contour)
        #expect(waves.flatMap(\.taps).count == 1)
        #expect(waves.reduce(0.0) { $0 + $1.duration } < 0.31)
        #expect(events.contains { $0.kind == .shatter && !$0.isContinuation })
    }

    @Test func staleTailCannotRecreateTheAttackOrSurviveASeek() throws {
        let frames = sceneFrames(count: 240) { time in
            let level = time < 0.05 ? 0.008 : 0.20
            return (level, 0.13, 0.025)
        }
        var scene = PlaybackHapticAnalysis.SceneRenderer()
        let events = render(&scene, frames, .blast, in: 0..<1)
        var line = PlaybackHapticTimeline()
        let generation = line.generation
        line.enqueue(events, generation: generation, sourceTime: 12.17, rate: 1)
        guard case .play(let trimmed) = line.next(sourceTime: 12.17, rate: 1) else {
            Issue.record("Expected only the remaining rumble")
            return
        }
        #expect(trimmed.sourceTime == 12.17)
        #expect(trimmed.isContinuation)
        #expect(try #require(contour(trimmed)).taps.isEmpty)
        #expect(PlaybackHapticMix.Duck(event: trimmed, start: 0, rate: 1) == nil)
        #expect(line.pendingAccents.isEmpty)
        line.invalidate()
        line.enqueue(events, generation: generation, sourceTime: 12, rate: 1)
        #expect(line.next(sourceTime: 12.25, rate: 1) == nil)
        scene = PlaybackHapticAnalysis.SceneRenderer()
        #expect(render(&scene, frames, nil, in: 0.5..<1.5).isEmpty)
    }

    @Test func skidAndCurbUseMeasuredDurationsAndIntervals() throws {
        let frames = sceneFrames(count: 220) { time in
            let value = time < 0.05 || time > 0.79 ? 0.009 : 0.13 + 0.04 * sin(time * 48)
            return (value, value * 0.09, value * 0.65)
        }
        var scene = PlaybackHapticAnalysis.SceneRenderer()
        let skid = render(&scene, frames, .skid, in: 0..<1)
        #expect(skid.count > 1)
        let contours = skid.compactMap(contour)
        #expect(contours.allSatisfy { $0.texture == .skid && $0.taps.isEmpty })
        #expect((0.72...0.85).contains(contours.reduce(0.0) { $0 + $1.duration }))
        let hits = [10, 26, 43, 58]
        let road = sceneFrames(count: 150) { time in
            let value = hits.contains(Int((time * 200).rounded())) ? 0.11 : 0.022
            return (value, value * 0.48, value * 0.15)
        }
        let curb = try #require(PlaybackHapticAnalysis.SceneRenderer.curb(road, in: 0..<0.75, after: -.infinity, rate: 1))
        let taps = try crackStrikes(in: curb)
        #expect(taps.count == hits.count)
        for (i, hit) in hits.enumerated() {
            #expect(abs(curb.sourceTime + taps[i].offset - (12 + Double(hit) / 200)) < 0.001)
        }
        #expect(render(&scene, road, nil, in: 0.75..<1.75).isEmpty)
        #expect(PlaybackHapticAnalysis.SceneRenderer.curb(road, in: 0..<0.17, after: -.infinity, rate: 1) == nil)
    }

    @Test func dynamicRangeKeepsBigMomentsAndRecoversAfterSilence() throws {
        var dynamics = PlaybackHapticAnalysis.DynamicRange()
        let light = PlaybackHapticEvent(sourceTime: 0, kind: .impact, intensity: 0.49)
        let heavy = PlaybackHapticEvent(sourceTime: 0.22, kind: .blast, intensity: 0.84)
        let pair = [light, heavy]
        #expect(dynamics.process(pair, in: 0..<1) == pair)
        #expect(dynamics.process(pair, in: 0..<1).isEmpty)
        for i in 1...60 {
            let t = Double(i) / 2
            _ = dynamics.process(pair, in: t..<(t + 1))
        }
        let busy = dynamics.process(pair, in: 30.5..<31.5)
        #expect(busy[0].intensity < light.intensity * 0.80)
        #expect(busy[1] == heavy)
        for i in 62...78 {
            let t = Double(i) / 2
            _ = dynamics.process([], in: t..<(t + 1))
        }
        #expect(dynamics.process(pair, in: 39.5..<40.5)[0].intensity > light.intensity * 0.98)
    }

    @Test func shortAndLongClassifierStepsShareThirtySecondsOfLoad() {
        func pressure(_ step: Double) -> Float {
            var dynamics = PlaybackHapticAnalysis.DynamicRange()
            for index in 0..<Int(31 / step) {
                let t = step * Double(index)
                let bed = PlaybackHapticEvent(sourceTime: t, kind: .engine, intensity: 0.32,
                    shape: .engineBed(duration: step, levels: [0.6, 0.6], sharpness: [0.2, 0.2]))
                _ = dynamics.process([bed], in: (t + step - 1)..<(t + step))
            }
            return dynamics.pressure
        }
        #expect(pressure(0.25) > 0.60)
        #expect(abs(pressure(0.25) - pressure(0.50)) < 0.025)
    }

    @Test func anEarlyShotNeedsRecentProofAndCannotEchoFromTheClassifier() throws {
        typealias A = PlaybackHapticAnalysis
        let frames = sceneFrames(count: 221) { t in
            abs(t - 1.075) < 0.001 ? (0.18, 0.025, 0.085) : (0.014, 0.006, 0.003)
        }
        let prior = A.Detection(event: .init(sourceTime: 12.95, kind: .crack, intensity: 0.7), frameTime: 0.95)
        var gate = A.EarlyAttacks()
        func observe(_ interference: Double) {
            gate.observe(end: 1, detections: [prior], matches: [.init(kind: .crack, confidence: 0.84)],
                         motor: false, interference: interference)
        }
        #expect(gate.scan(frames, rate: 1).isEmpty)
        gate = .init()
        observe(0)
        let shot = try #require(gate.scan(frames, rate: 1).first)
        #expect(abs(shot.sourceTime - 13.075) < 0.001)
        #expect(gate.scan(frames, rate: 1).isEmpty)
        #expect(gate.reconcile(shot, rate: 1).isEmpty)
        let later = PlaybackHapticEvent(sourceTime: 13.075, kind: .crack, intensity: 0.6,
            shape: .strikes([.init(offset: 0, level: 1), .init(offset: 0.073, level: 0.9)]))
        let rest = try #require(gate.reconcile(later, rate: 1).first)
        #expect(abs(rest.sourceTime - 13.148) < 0.001)
        #expect(try crackStrikes(in: rest).count == 1)
        let blast = PlaybackHapticEvent(sourceTime: 13.076, kind: .blast, intensity: 0.9, shape: .contour(
            .init(texture: .shock, isContinuation: false, duration: 0.2, levels: [1, 0], sharpness: [0.3, 0.1],
                  taps: [.init(offset: 0, level: 1)])))
        let tail = try #require(gate.reconcile(blast, rate: 1).first)
        #expect(tail.isContinuation && contour(tail)?.taps.isEmpty == true)
        let train = PlaybackHapticEvent(sourceTime: 13, kind: .crack, intensity: 0.7,
            shape: .strikes([0, 0.075, 0.150].map { .init(offset: $0, level: 1) }))
        let split = gate.reconcile(train, rate: 1)
        #expect(split.count == 2 && split.first?.sourceTime == 13 && split.last?.sourceTime == 13.15)
        gate = .init()
        observe(0.8)
        #expect(gate.scan(frames, rate: 1).isEmpty)
        gate = .init()
        #expect(gate.scan(frames, rate: 1).isEmpty)
    }

    @Test func isolatedPacketsRecoverABurstWhileTheFirstOnsetIsStillQueued() throws {
        func shot(_ t: Double, _ force: Float) -> PlaybackHapticEvent {
            .init(sourceTime: t, kind: .crack, intensity: force, shape: .strikes([.init(offset: 0, level: 1)]))
        }
        var timeline = PlaybackHapticTimeline()
        for event in [shot(21, 0.4), shot(21.057, 0.8), shot(21.129, 0.5)] {
            timeline.enqueue([event], generation: 0, sourceTime: 20.86, rate: 1)
        }
        guard case .play(let burst) = timeline.next(sourceTime: 20.99, rate: 1) else {
            Issue.record("Missing burst")
            return
        }
        let taps = try crackStrikes(in: burst)
        #expect(burst.sourceTime == 21 && burst.intensity == 0.8)
        #expect(taps.count == 3 && taps.first?.level == 0.5)
        #expect(abs(burst.lastCrackOffset - 0.129) < 0.0001)
        timeline.invalidate()
        #expect(timeline.next(sourceTime: 21, rate: 1) == nil)
    }

    @Test func layerMemoryCannotRenewItsOwnProofOrFollowAChannelCut() {
        var memory = PlaybackHapticAnalysis.SourceMemory()
        var frames = sceneFrames(count: 60) { _ in (0.091, 0.045, 0.021) }
        for i in frames.indices {
            frames[i].spatial = .init(pan: 0.7, bassPan: 0.72, treblePan: 0, lfe: 0, lfeBed: 0.01)
        }
        memory.confirm(frames, end: 1, hz: 135)
        #expect(memory.follows(frames, end: 1.5, hz: 146, lifetime: 1.25))
        #expect(!memory.follows(frames, end: 1.5, hz: 210, lifetime: 1.25))
        #expect(!memory.follows(frames, end: 2.5, hz: 136, lifetime: 1.25))
        for i in frames.indices {
            frames[i].spatial = .init(pan: -0.7, bassPan: -0.6, treblePan: 0, lfe: 0, lfeBed: 0.01)
        }
        #expect(!memory.follows(frames, end: 1.5, hz: 136, lifetime: 1.25))
    }

    @Test func earlyMotorImpactNeedsLowBodyAndStopsOnMusicOrStaleContext() throws {
        typealias A = PlaybackHapticAnalysis
        let body = sceneFrames(count: 221) { t in
            (1.050..<1.085).contains(t) ? (0.20, 0.085, 0.042) : (0.023, 0.009, 0.003)
        }
        func scan(end: Double, music: Double, frames: [A.Frame]) -> [PlaybackHapticEvent] {
            var fast = A.EarlyAttacks()
            fast.observe(end: end, detections: [], matches: [], motor: true, interference: 0, music: music)
            let result = fast.scan(frames, rate: 1)
            #expect(fast.scan(frames, rate: 1).isEmpty)
            return result
        }
        let first = try #require(scan(end: 1, music: 0, frames: body).first)
        #expect(first.kind == .impact && abs(first.sourceTime - 13.05) < 0.001)
        #expect(scan(end: 0.2, music: 0, frames: body).isEmpty)
        #expect(scan(end: 1, music: 0.82, frames: body).isEmpty)
        #expect(scan(end: 1, music: 0, frames: Array(body.prefix(213))).isEmpty)
    }

    @Test func roadContinuationRequiresAMeasuredTapBeforeTheDeadline() {
        typealias R = PlaybackHapticAnalysis.SceneRenderer
        let frames = sceneFrames(count: 100) { t in
            abs(t - 0.28) < 0.001 ? (0.15, 0.065, 0.02) : (0.015, 0.007, 0.003)
        }
        func next(_ period: Double, _ end: Double) -> PlaybackHapticEvent? {
            R.curb(frames, in: 0.25..<0.5, after: 12.20, rate: 1, previousPeriod: period, expiry: end)
        }
        #expect(next(0.08, 12.49)?.sourceTime == 12.28)
        #expect(next(0.13, 12.49) == nil)
        #expect(next(0.08, 12.25) == nil)
    }

    @Test func concurrentLayersReserveHeadroomWithoutMutingOneAnother() throws {
        typealias E = PlaybackHapticEvent
        let shape = E.Shape.engineBed(duration: 0.25, levels: [0.6, 0.95], sharpness: [0.2, 0.2])
        let motor = E(sourceTime: 1, kind: .engine, intensity: 0.32, shape: shape)
        let rotor = E(sourceTime: 1, kind: .sound(.helicopter), intensity: 0.34, shape: shape)
        let duck = try #require(PlaybackHapticMix.Duck(event: rotor, start: 0.02, rate: 1, bed: motor))
        #expect(duck.gain(at: 0.10) > 0.65 && duck.gain(at: 0.10) < 1)
        #expect(duck.gain(at: 0.42) == 1)
        #expect(PlaybackHapticMix.Duck(event: motor, start: 0, rate: 1, bed: motor) == nil)
        let hit = E(sourceTime: 1, kind: .impact, intensity: 0.6, pan: 0.7)
        let nearby = E(sourceTime: 1, kind: .impact, intensity: 0.84, pan: 0.6)
        let far = E(sourceTime: 1, kind: .impact, intensity: 0.84, pan: -0.6)
        let gain = PlaybackHapticMix.foregroundGain(hit, overlapping: [nearby])
        #expect(gain > 0.40 && gain < PlaybackHapticMix.foregroundGain(hit, overlapping: [far]))
        #expect(PlaybackHapticMix.foregroundGain(nearby, overlapping: [hit]) == 1)
    }

    @Test func centreDialogueDoesNotMaskIndependentSurroundOrBass() {
        var frames = measuredFrames([0.01, 0.02, 0.20, 0.09, 0.05, 0.03])
        for i in frames.indices {
            frames[i].spatial = .init(pan: 0, bassPan: nil, treblePan: nil, lfe: 0.01, lfeBed: 0.006,
                                      front: 0.03, surround: 0.01, centre: 0.60)
        }
        #expect(PlaybackHapticAnalysis.dialogueDominates(frames, at: 0.01))
        frames[2].spatial?.surround = 0.32
        #expect(!PlaybackHapticAnalysis.dialogueDominates(frames, at: 0.01))
        frames[2].spatial?.surround = 0
        frames[3].spatial = .init(pan: nil, bassPan: nil, treblePan: nil, lfe: 0.15, lfeBed: 0.006)
        #expect(!PlaybackHapticAnalysis.dialogueDominates(frames, at: 0.01))
        #expect(!PlaybackHapticAnalysis.dialogueDominates(measuredFrames([0.01, 0.02, 0.20]), at: 0.01))
    }

    @Test func continuingRumbleYieldsToNewImpactAndDoesNotMaskGlass() throws {
        var scene = PlaybackHapticAnalysis.SceneRenderer()
        let frames = sceneFrames(count: 240) { _ in (0.25, 0.14, 0.05) }
        let events = render(&scene, frames, .impact, in: 0..<1)
        let continuation = try #require(events.first { $0.isContinuation })
        let time = continuation.sourceTime + 0.02
        let hit = PlaybackHapticEvent(sourceTime: time, kind: .impact, intensity: 0.58)
        let glass = PlaybackHapticEvent(sourceTime: time + 0.11, kind: .shatter, intensity: 0.50)
        #expect(PlaybackHapticTimeline.conflicts(continuation, hit, rate: 1))
        #expect(PlaybackHapticTimeline.prefers(hit, over: continuation))
        #expect(!PlaybackHapticTimeline.conflicts(continuation, glass, rate: 1))
        var line = PlaybackHapticTimeline()
        line.enqueue([continuation, hit, glass], generation: line.generation, sourceTime: 12.0, rate: 1)
        #expect(line.next(sourceTime: time - 0.03, rate: 1) == .play(hit))
        line.removeFirst()
        #expect(line.next(sourceTime: glass.sourceTime, rate: 1) == .play(glass))
    }

    @Test func discreteMixMatchesFloatTapGainWithoutBoostingTheEffectsStem() throws {
        let tags = [kAudioChannelLayoutTag_Stereo, kAudioChannelLayoutTag_WAVE_5_1_A,
                    kAudioChannelLayoutTag_WAVE_5_1_B, kAudioChannelLayoutTag_WAVE_7_1]
        for tag in tags {
            let layout = try #require(AVAudioChannelLayout(layoutTag: tag))
            let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
            let groups = PlaybackHapticAnalysis.ChannelGroups(format: format, matchTapDownmix: true)
            let n = Int(format.channelCount)
            let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n + 1)))
            pcm.frameLength = pcm.frameCapacity
            let planes = try #require(pcm.floatChannelData)
            for c in 0..<n {
                for i in 0...n { planes[c][i] = i == c || i == n ? 1 : 0 }
            }
            let mix = try groups.mono(pcm, samples: planes)
            let effects = try groups.mono(pcm, samples: planes, effectsOnly: true)
            // Unit impulses measured with the pinned Float32 resampler, including
            // simultaneous peaks above unity and no LFE in either classifier.
            let expected: [Float] = [0.70710677, 0.70710677, 1, 0, 0.5, 0.5, 0.5, 0.5]
            for i in 0...n {
                let full = i == n ? expected.prefix(n).reduce(0, +) : expected[i]
                let side = full - (n > 2 && (i == 2 || i == n) ? 1 : 0)
                #expect(abs(mix.floatChannelData![0][i] - full) < 0.00001)
                #expect(abs(effects.floatChannelData![0][i] - side) < 0.00001)
            }
        }
    }

    @Test func separatedMixKeepsSurroundAndRejectsCentreDialogueAndLFE() throws {
        let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A))
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        let groups = PlaybackHapticAnalysis.ChannelGroups(format: format)
        #expect(groups.hasSeparateEffects)
        #expect(groups.frontLeft == [0] && groups.surroundLeft == [4] && groups.surroundRight == [5])
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2_400))
        pcm.frameLength = 2_400
        let p = try #require(pcm.floatChannelData)
        for i in 0..<2_400 {
            for c in 0..<6 { p[c][i] = 0 }
            p[2][i] = 0.49
            p[3][i] = 0.36
            if i >= 1_200 { p[5][i] = 0.33 }
        }
        let mix = try groups.mono(pcm, samples: p)
        let sides = try groups.mono(pcm, samples: p, effectsOnly: true)
        let fx = try #require(sides.floatChannelData?[0])
        #expect(fx[0] == 0)
        #expect(abs(fx[1_200] - 0.33 / 4) < 0.001)
        var audio = PlaybackHapticAnalysis.AudioEnvelope()
        audio.append(samples: UnsafeBufferPointer(start: mix.floatChannelData?[0], count: 2_400),
                     sourceTime: 6, spatialSamples: p, channels: groups)
        let spatial = try #require(audio.frames.last?.spatial)
        #expect(spatial.surround > 0.32 && spatial.front == 0)
        #expect(spatial.centre > 0.48 && spatial.lfe > 0.35)
        let stereo = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        #expect(!PlaybackHapticAnalysis.ChannelGroups(format: stereo).hasSeparateEffects)
    }

    private func contour(_ event: PlaybackHapticEvent) -> PlaybackHapticEvent.Contour? {
        guard case .contour(let wave) = event.shape else { return nil }
        return wave
    }

    private func sceneFrames(count: Int, levels: (Double) -> (Double, Double, Double)) -> [PlaybackHapticAnalysis.Frame] {
        var previous = 0.01
        return (0..<count).map { index in
            let time = Double(index) * PlaybackHapticAnalysis.AudioEnvelope.frameDuration
            let (level, bass, treble) = levels(time)
            defer { previous = level }
            return .init(time: time, sourceTime: 12 + time, level: level, bass: bass, treble: treble,
                         levelBed: 0.022, bassBed: 0.009, trebleBed: 0.006, edge: level / previous)
        }
    }

    private func render(_ renderer: inout PlaybackHapticAnalysis.SceneRenderer,
                        _ frames: [PlaybackHapticAnalysis.Frame], _ kind: PlaybackHapticEvent.Kind?,
                        in window: Range<Double>, rate: Double = 1) -> [PlaybackHapticEvent] {
        let detections: [PlaybackHapticAnalysis.Detection] = kind.map {
            [.init(event: .init(sourceTime: 12.05, kind: $0, intensity: 0.79), frameTime: 0.05)]
        } ?? []
        return renderer.render(detections: detections, bed: [], shifts: [], frames: frames, in: window,
                               matches: [], rate: rate, engine: false, background: 0.1, music: 0.02)
    }

    @Test func fullDecoderLeadFitsBedsAndIndependentForeground() {
        typealias Event = PlaybackHapticEvent
        for rate in [1.0, 0.5] {
            var timeline = PlaybackHapticTimeline()
            let duration = 0.25 * rate
            let beds = (0..<Int(10 / duration)).map { i in
                Event(sourceTime: 50 + Double(i) * duration, kind: .engine, intensity: 0.3,
                      shape: .engineBed(duration: duration, levels: [0.2,0.3], sharpness: [0.2,0.2]))
            }
            let hits = (0..<64).map { i in
                Event(sourceTime: 50.03 + Double(i) * 0.15, kind: .crack, intensity: 0.8)
            }
            timeline.enqueue(beds + hits, generation: 0, sourceTime: 50, rate: rate)
            for expected in (beds + hits).sorted(by: { $0.sourceTime < $1.sourceTime }) {
                let result = timeline.next(sourceTime: expected.sourceTime, rate: rate)
                #expect(result == .play(expected))
                if result != nil { timeline.removeFirst() }
            }
            #expect(timeline.next(sourceTime: 60, rate: rate) == nil)
            timeline.enqueue(beds, generation: 0, sourceTime: 50, rate: rate)
            timeline.invalidate()
            #expect(timeline.next(sourceTime: 50, rate: rate) == nil)
        }
    }

    @Test func roadKeepsItsRhythmAndYieldsOnlyAtTheImpact() throws {
        let taps = [0.0, 0.1, 0.2, 0.3].map { PlaybackHapticEvent.Shape.Strike(offset: $0, level: 1) }
        let road = PlaybackHapticEvent(sourceTime: 1, kind: .vehicle, intensity: 0.43, shape: .strikes(taps))
        let hit = PlaybackHapticEvent(sourceTime: 1.1, kind: .impact, intensity: 0.85)
        #expect(!PlaybackHapticTimeline.conflicts(road, hit, rate: 1))
        #expect(PlaybackHapticTimeline.conflicts(road, road, rate: 1))
        let result = try #require(PlaybackHapticMix.roadTexture(road, accents: [hit], rate: 1))
        guard case .strikes(let mixed) = result.shape else { Issue.record("Missing road"); return }
        #expect(mixed.map(\.offset) == taps.map(\.offset))
        #expect(mixed.map(\.level) == [1, 0.22, 1, 1])
        var timeline = PlaybackHapticTimeline()
        timeline.enqueue([road, hit], generation: 0, sourceTime: 0, rate: 1)
        #expect(timeline.pendingAccents == [road, hit])
        #expect(try PlaybackHapticPattern.make(for: result, rate: 1).duration == 0.3)
    }

    @Test func roadOnlyYieldsCompletelyWhenTheWholeRhythmDuplicatesMeasuredShots() throws {
        typealias Event = PlaybackHapticEvent
        func train(_ kind: Event.Kind, _ start: Double, _ times: [Double]) -> Event {
            let taps = times.map { Event.Shape.Strike(offset: $0, level: 1) }
            return Event(sourceTime: start, kind: kind, intensity: 0.6, shape: .strikes(taps))
        }
        let road = train(.vehicle, 19, [0, 0.06, 0.12, 0.175, 0.235, 0.29, 0.345])
        let first = train(.crack, 18.94, [0, 0.06, 0.12, 0.18])
        let next = train(.crack, 19.18, [0, 0.06, 0.12, 0.17])
        for rate in [0.85, 1, 1.5] {
            #expect(PlaybackHapticMix.roadTexture(road, accents: [next, first], rate: rate) == nil)
            let partial = try #require(PlaybackHapticMix.roadTexture(road, accents: [first], rate: rate))
            let hits = try crackStrikes(in: partial)
            #expect(hits.count == 7 && hits[0].level < hits[6].level)
            let other = train(.vehicle, 19, [0, 0.06, 0.145, 0.175, 0.235, 0.29, 0.345])
            #expect(PlaybackHapticMix.roadTexture(other, accents: [first, next], rate: rate) != nil)
        }
    }

    @Test func strongerAccentsTakePriorityOverNearbyTransport() {
        var timeline = PlaybackHapticTimeline()
        let early = PlaybackHapticEvent(sourceTime: 1, kind: .vehicle, intensity: 0.5)
        let train = PlaybackHapticEvent(sourceTime: 4.9, kind: .sound(.train), intensity: 0.5)
        let impact = PlaybackHapticEvent(sourceTime: 5, kind: .impact, intensity: 0.5)
        let blast = PlaybackHapticEvent(sourceTime: 5.02, kind: .blast, intensity: 0.8)
        timeline.enqueue([early, train, impact], generation: timeline.generation, sourceTime: 1, rate: 1)
        #expect(timeline.next(sourceTime: 5, rate: 1) == .play(impact))
        timeline.enqueue([blast], generation: timeline.generation, sourceTime: 5, rate: 1)
        #expect(timeline.next(sourceTime: 5, rate: 1) == .play(blast))
        #expect(timeline.next(sourceTime: blast.sourceTime, rate: 1) == .play(blast))
        timeline.removeFirst()
        #expect(timeline.next(sourceTime: 5.2, rate: 1) == nil)
    }
    #if DEBUG
    @Test func diagnosticTimingAndSelectionAreBoundedToFourClips() {
        #expect(HapticSceneClip.allCases.map(\.range) == [150..<330, 800..<870, 1_145..<1_360, 6_275..<6_480])
        #expect(HapticSceneClip(rawValue: "../movie") == nil)
        #expect(HapticSceneClip.allCases.reduce(0.0) { $0 + $1.range.upperBound - $1.range.lowerBound } == 670)
    }

    @Test func diagnosticProfileOnlyResolvesAnUnambiguousAuthorizedCard() {
        let card = RememberedUser(id: "2", serverID: "one", name: "target", imageTag: nil, token: "")
        let other = RememberedUser(id: "1", serverID: "one", name: "other", imageTag: nil, token: "")
        let users = [other, card]
        #expect(HapticSceneProfile.resolve("target", on: "one", in: users, active: "1", allowSelection: false) == nil)
        #expect(HapticSceneProfile.resolve("target", on: "one", in: users, active: "2", allowSelection: false)?.userID == "2")
        #expect(HapticSceneProfile.resolve("target", on: "one", in: users, active: "1", allowSelection: true)?.userID == "2")
        #expect(HapticSceneProfile.resolve("target", on: "two", in: users, active: "2", allowSelection: true) == nil)
        #expect(HapticSceneProfile.resolve("target", on: "one", in: users + [card], active: "2", allowSelection: true) == nil)
        #expect(HapticSceneProfile.resolve("missing", on: "one", in: users, active: "1", allowSelection: true) == nil)
    }

    @Test func diagnosticsExplainDroppedEventsWithoutChangingTheTimeline() {
        let reasons = Mutex<[String]>([])
        var normal = PlaybackHapticTimeline()
        var traced = PlaybackHapticTimeline()
        traced.recordDrop = { _, reason in reasons.withLock { $0.append(reason) } }
        let events: [PlaybackHapticEvent] = [
            .init(sourceTime: 9, kind: .impact, intensity: 0.6),
            .init(sourceTime: 25, kind: .impact, intensity: 0.6),
            .init(sourceTime: 11, kind: .impact, intensity: 0.8),
            .init(sourceTime: 11.01, kind: .vehicle, intensity: 0.48)
        ]
        normal.enqueue(events, generation: 0, sourceTime: 10, rate: 1)
        traced.enqueue(events, generation: 0, sourceTime: 10, rate: 1)
        let first = normal.next(sourceTime: 10.96, rate: 1)
        let actual = traced.next(sourceTime: 10.96, rate: 1)
        #expect(first == actual)
        traced.invalidate()
        let recorded = reasons.withLock { $0 }
        #expect(recorded == ["lateAtEnqueue", "tooEarly", "conflict", "clear"])
    }

    @Test func featureTraceKeepsBothEnvelopesOnTheSameFrameAxis() throws {
        typealias A = PlaybackHapticAnalysis
        let full = sceneFrames(count: 21) { _ in (0.08, 0.06, 0.02) }
        let side = sceneFrames(count: 21) { _ in (0.12, 0.01, 0.03) }
        let input = full[1...]
        let encoded = try #require(A.packFeatures(input, effects: side[1...], mainPitch: .init(), sidePitch: .init()))
        let bytes = try #require(Data(base64Encoded: encoded))
        #expect(bytes.count == 20 * 25 * MemoryLayout<Float>.size)
        func value(_ index: Int) -> Float {
            bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: index * 4, as: Float.self) }
        }
        #expect(value(1) == 0.08 && value(8) == 0.12)
        #expect(value(19 * 25) == 0.095)
        #expect(value(20) == 2)
        #expect(A.packFeatures(input, effects: side[0..<20], mainPitch: .init(), sidePitch: .init()) == nil)
    }

    @Test func diagnosticsCaptureSilentIntervalsAndResetSourceTime() throws {
        let times = Mutex<[String]>([])
        let analyzer = try PlaybackHapticAnalysis { row in
            if row["type"] == "signal", let time = row["pts"] {
                times.withLock { $0.append(time) }
            }
        }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 9_600))
        pcm.frameLength = 9_600
        pcm.floatChannelData?[0].update(repeating: 0, count: 9_600)
        _ = try analyzer.consume(pcm, sourceTime: 150)
        analyzer.reset()
        _ = try analyzer.consume(pcm, sourceTime: 800)
        let captured = times.withLock { $0.compactMap(Double.init) }
        #expect(captured == [150, 150.1, 800, 800.1])
    }
    #endif

}

extension PlaybackHapticsTests {
    @Test func musicBridgeRecoversOnlyAnUnsentApproachAndCannotRenewItself() throws {
        typealias A = PlaybackHapticAnalysis
        let frames: [A.Frame] = (0..<900).map { i in
            let t = Double(i) * 0.005
            return .init(time: t, sourceTime: 30 + t, level: 0.1, bass: 0.05, treble: 0.02,
                         levelBed: 0.1, bassBed: 0.05, trebleBed: 0.02, edge: 1)
        }
        let weak = A.MotorCues(race: 0.33, rev: 0.16)
        var engine = A.EngineBed()
        func feed(_ motor: A.MotorCues, _ time: Double) -> [PlaybackHapticEvent] {
            engine.events(frames: frames, in: time..<(time + 1), confidence: motor.specific,
                          background: 0.91, rate: 1, motor: motor, music: 0.91)
        }
        #expect(feed(weak, 0).isEmpty)
        let onset = feed(.init(race: 0.83), 0.5)
        #expect(onset.first?.sourceTime == 30.5)
        #expect(engine.pickupDuration == 0.5)
        let next = feed(weak, 1)
        #expect(engine.confirmation == "masked")
        #expect(next.first?.sourceTime == 31.5)
        #expect(engine.pickupDuration == 0)
        for i in 3...7 { _ = feed(weak, Double(i) * 0.5) }
        #expect(!engine.isPresent)
        engine = .init()
        #expect(feed(.init(race: 0.33, rev: 0.16, speech: 0.75), 0).isEmpty)
        #expect(feed(.init(race: 0.85), 0.5).first?.sourceTime == 31)
        #expect(engine.pickupDuration == 0)
    }

    @Test func mixedApproachNeedsRepeatedMotionAndNeverRestartsOnConstantScores() {
        typealias A = PlaybackHapticAnalysis
        let frames: [A.Frame] = (0..<1200).map { i in
            let t = Double(i) * 0.005
            return .init(time: t, sourceTime: 30 + t, level: 0.1, bass: 0.05, treble: 0.02,
                         levelBed: 0.1, bassBed: 0.05, trebleBed: 0.02, edge: 1)
        }
        var engine = A.EngineBed()
        func feed(_ motor: A.MotorCues, _ time: Double) -> [PlaybackHapticEvent] {
            engine.events(frames: frames, in: time..<(time + 1), confidence: motor.specific,
                          background: 0.77, rate: 1, motor: motor, music: 0.77)
        }
        let first = A.MotorCues(race: 0.31, rev: 0.26, passing: 0.18)
        let second = A.MotorCues(race: 0.31, rev: 0.29, passing: 0.16)
        #expect(feed(first, 0).isEmpty)
        #expect(feed(second, 0.5).first?.sourceTime == 30.5)
        #expect(engine.confirmation == "approach")
        for i in 2...6 { _ = feed(second, Double(i) * 0.5) }
        #expect(feed(second, 3.5).isEmpty)
        #expect(!engine.isPresent)
        engine = .init()
        let faint = A.MotorCues(race: 0.21, rev: 0.16)
        #expect(feed(faint, 0).isEmpty)
        #expect(feed(faint, 0.5).isEmpty)
        #expect(feed(.init(race: 0.52, rev: 0.15, passing: 0.24), 1).first?.sourceTime == 31)
        engine = .init()
        #expect(feed(first, 0).isEmpty)
        #expect(feed(second, 2).isEmpty)
    }

    @Test func rotorNeedsTwoWindowsTracksPulseRateAndCoexistsWithMotorAndAccents() throws {
        typealias A = PlaybackHapticAnalysis
        let frames = sceneFrames(count: 520) { t in
            let low = 0.032 + 0.014 * cos(2 * .pi * 12.5 * t)
            return (0.10, low, 0.01)
        }
        var rotor = A.Rotor()
        func feed(_ score: Double, _ time: Double) -> [PlaybackHapticEvent] {
            rotor.events(frames: frames, in: time..<(time + 1), confidence: score, rate: 1, background: 0.3)
        }
        #expect(feed(0.55, 0).isEmpty)
        let start = feed(0.94, 0.5)
        #expect(abs(rotor.frequency - 12.5) < 0.1)
        let more = feed(0.82, 1)
        let last = try #require(start.last)
        let next = try #require(more.first)
        #expect(last.isRotor && !last.isEngineBed)
        #expect(next.sourceTime == 13.5)
        let lastLevels = try engineBedLevels(in: last)
        let nextLevels = try engineBedLevels(in: next)
        #expect(lastLevels.last == nextLevels.first)
        let motor = PlaybackHapticEvent(sourceTime: next.sourceTime, kind: .engine, intensity: 0.32, shape: next.shape)
        let blast = PlaybackHapticEvent(sourceTime: next.sourceTime, kind: .blast, intensity: 0.81)
        #expect(!PlaybackHapticTimeline.conflicts(motor, next, rate: 1))
        #expect(!PlaybackHapticTimeline.conflicts(blast, next, rate: 1))
        #expect(PlaybackHapticTimeline.conflicts(next, next, rate: 1))
        let release = feed(0, 1.5)
        #expect(!rotor.isActive)
        let final = try #require(release.last)
        let finalLevels = try engineBedLevels(in: final)
        #expect((finalLevels.last ?? 1) < 0.035)
        for event in start + more + release {
            #expect(try PlaybackHapticPattern.make(for: event, rate: 1).duration <= 0.251)
        }
        var reset = A.Rotor()
        #expect(reset.events(frames: frames, in: 1..<2, confidence: 0.94, rate: 1, background: 0).isEmpty)
        #expect(reset.events(frames: frames, in: 1.5..<2.5, confidence: 0, rate: 1, background: 0).isEmpty)
    }

    @Test func rotorStaysContinuousAcrossVaryingLabelsAndTruncatedBursts() throws {
        // Rounded classifier scores from a chase. Audio levels are synthetic.
        let scores = [0.53, 0.95, 0.96, 0.80, 0.79, 0.97, 0.84, 0.69, 0.78, 0.69]
        let frames = sceneFrames(count: 1100) { _ in (0.10, 0.036, 0.01) }
        var rotor = PlaybackHapticAnalysis.Rotor()
        var events = [PlaybackHapticEvent]()
        for (index, score) in scores.enumerated() {
            let t = Double(index) * 0.5
            events += rotor.events(frames: frames, in: t..<(t + 1), confidence: score,
                                   rate: 1, background: 0.53)
        }
        #expect(events.count == 20)
        for (i, event) in events.enumerated() {
            #expect(abs(event.sourceTime - (12.5 + 0.25 * Double(i))) < 0.001)
        }
        let first = try #require(events.first)
        let burst = PlaybackHapticEvent(sourceTime: 12.46, kind: .crack, intensity: 0.65,
            shape: .strikes([.init(offset: 0, level: 1), .init(offset: 0.1, level: 1)]))
        var timeline = PlaybackHapticTimeline()
        timeline.enqueue([burst] + events, generation: 0, sourceTime: 12, rate: 1)
        let next = timeline.next(sourceTime: 12.495, rate: 1)
        #expect(next == .play(first))
        timeline.invalidate()
        #expect(timeline.next(sourceTime: 12.56, rate: 1) == nil)
    }

    @Test func lateRoadPatternNeverDelaysAnEarlierCollision() {
        let road = PlaybackHapticEvent(sourceTime: 10, kind: .vehicle, intensity: 0.4,
            shape: .strikes([.init(offset: 0, level: 1), .init(offset: 0.23, level: 1)]))
        let collision = PlaybackHapticEvent(sourceTime: 10.12, kind: .impact, intensity: 0.7)
        var timeline = PlaybackHapticTimeline()
        timeline.enqueue([road, collision], generation: 0, sourceTime: 9, rate: 1)
        let next = timeline.next(sourceTime: 10.10, rate: 1)
        #expect(next == .play(collision))
        guard next == .play(collision) else { return }
        timeline.removeFirst()
        guard case .play(let tap) = timeline.next(sourceTime: 10.21, rate: 1) else {
            Issue.record("Missing remaining road tap")
            return
        }
        #expect(abs(tap.sourceTime - 10.23) < 0.001)
    }

    @Test func compactBlastWaitsForOverlapAndYieldsToThePrimaryAttack() {
        typealias A = PlaybackHapticAnalysis
        let candidate = A.Detection(event: .init(sourceTime: 30.76, kind: .blast, intensity: 0.4,
                                                 isCompactBlast: true), frameTime: 0.76)
        let strong = A.Detection(event: .init(sourceTime: 30.59, kind: .blast, intensity: 0.8), frameTime: 0.59)
        var selection = A.CompactBlastSelection()
        #expect(selection.take([candidate], primary: [], in: 0..<1, rate: 1) == nil)
        #expect(selection.take([candidate], primary: [strong], in: 0.5..<1.5, rate: 1) == nil)
        selection = .init()
        #expect(selection.take([candidate], primary: [], in: 0..<1, rate: 1) == nil)
        let confirmed = selection.take([candidate], primary: [], in: 0.5..<1.5, rate: 1)
        #expect(confirmed?.event.sourceTime == 30.76)
        #expect(selection.take([candidate], primary: [], in: 1..<2, rate: 1) == nil)
        selection = .init()
        #expect(selection.take([candidate], primary: [], in: 0..<1, rate: 1, step: 0.25) == nil)
        let fast = selection.take([], primary: [], in: 0.25..<1.25, rate: 1, step: 0.25)
        #expect(fast?.event.sourceTime == 30.76)
        #expect(selection.take([candidate], primary: [], in: 0.5..<1.5, rate: 1, step: 0.25) == nil)
        selection = .init()
        #expect(selection.take([candidate], primary: [], in: 0..<1, rate: 1) == nil)
        selection = .init()
        #expect(selection.take([], primary: [], in: 0.5..<1.5, rate: 1) == nil)
    }

    @Test func maskedSmallBlastNeedsLowBodyAndCorroborationAndKeepsItsOwnStart() throws {
        typealias A = PlaybackHapticAnalysis
        let labels = A.supportedLabels(in: ["boom", "artillery_fire"])
        let classifications: [(identifier: String, confidence: Double)] = [
            ("music", 0.9), ("boom", 0.54), ("artillery_fire", 0.59)
        ]
        let scored = A.classifyWindow(classifications, labels: labels)
        #expect(scored.matches.isEmpty)
        var frames = sceneFrames(count: 200) { t in
            (0.2..<0.27).contains(t) ? (0.035, 0.024, 0.008) : (0.012, 0.004, 0.003)
        }
        func detect(_ cues: A.BlastCues) -> [A.Detection] {
            A.confirmEvents(matches: [], frames: frames, in: 0..<1, background: 0.9, blast: cues)
        }
        let hit = try #require(detect(scored.blast).first)
        #expect(hit.compactBlast && hit.event.kind == .blast && hit.event.intensity < 0.60)
        #expect(abs(hit.event.sourceTime - 12.2) < 0.001)
        #expect(detect(.init(boom: 0.7)).isEmpty)
        #expect(detect(.init(boom: 0.6, burst: 0.56, competing: 0.8)).isEmpty)
        #expect(A.confirmEvents(matches: [], frames: frames, in: 0..<1, after: [.blast: hit],
                                background: 0.9, blast: scored.blast).isEmpty)
        var renderer = A.SceneRenderer()
        let output = renderer.render(detections: [hit], bed: [], shifts: [], frames: frames, in: 0..<1,
                                     matches: [], rate: 1, engine: false, background: 0.9, music: 0.9)
        let first = try #require(output.first)
        #expect(contour(first)?.texture == .shock)
        #expect(first.isCompactBlast)
        let burst = PlaybackHapticEvent(sourceTime: first.sourceTime + 0.04, kind: .crack, intensity: 0.68,
            shape: .strikes([.init(offset: 0, level: 1), .init(offset: 0.08, level: 1)]))
        for order in [[first, burst], [burst, first]] {
            var timeline = PlaybackHapticTimeline()
            timeline.enqueue(order, generation: 0, sourceTime: 12, rate: 1)
            #expect(timeline.pendingAccents == [burst])
        }
        #expect(output.compactMap(contour).reduce(0.0) { $0 + $1.duration } <= 0.281)
        for index in 40..<54 {
            frames[index].spatial = .init(pan: nil, bassPan: nil, treblePan: nil, lfe: 0.05, lfeBed: 0.006)
        }
        #expect(detect(.init(boom: 0.7)).isEmpty)
        let lowBackground = A.confirmEvents(matches: [], frames: frames, in: 0..<1,
                                            background: 0.3, blast: .init(boom: 0.7))
        #expect(lowBackground.count == 1)
        frames = sceneFrames(count: 200) { t in t == 0.2 ? (0.06, 0.03, 0.01) : (0.01, 0.004, 0.003) }
        #expect(detect(scored.blast).isEmpty)
    }

    @Test func vehicleLabelsUnderMusicNeedCorroborationAndCannotHoldForever() {
        typealias Analysis = PlaybackHapticAnalysis
        let frames: [Analysis.Frame] = (0..<800).map { index in
            let time = Double(index) * Analysis.AudioEnvelope.frameDuration
            return .init(time: time, sourceTime: time, level: 0.1, bass: 0.05, treble: 0.02,
                         levelBed: 0.1, bassBed: 0.05, trebleBed: 0.02, edge: 1)
        }
        let mixed = Analysis.classifyWindow([
            (identifier: "music", confidence: 0.696),
            (identifier: "race_car", confidence: 0.468),
            (identifier: "engine_accelerating_revving", confidence: 0.288),
            (identifier: "car_passing_by", confidence: 0.239)
        ], labels: [:])
        var bed = Analysis.EngineBed()
        let weak = Analysis.MotorCues(race: 0.27, rev: 0.23)
        func feed(_ motor: Analysis.MotorCues, at start: Double) -> Bool {
            !bed.events(frames: frames, in: start..<(start + 1), confidence: motor.specific,
                        background: mixed.backgroundConfidence, rate: 1, motor: motor).isEmpty
        }
        #expect(!feed(.init(race: 0.468), at: 0))
        bed = .init()
        #expect(feed(mixed.motor, at: 0))
        #expect(bed.confirmation == "vehicleLabels")
        #expect(feed(weak, at: 0.5))
        #expect(bed.confirmation == "context")
        for index in 2...6 { _ = feed(weak, at: Double(index) * 0.5) }
        #expect(!bed.isPresent)
        #expect(bed.confirmation == "none")
    }

    @Test func pitchGlideNeedsSpecificVehicleEvidenceUnderMusic() {
        typealias Analysis = PlaybackHapticAnalysis
        func audible(_ sweep: Bool, race: Double) -> Bool {
            var phase = 0.0
            let samples = (0..<48_000).map { index -> Float in
                let hz = 160.0 + (sweep ? Double(index) * 0.002 : 0)
                phase += 2 * .pi * hz / 48_000
                return Float(0.24 * sin(phase))
            }
            var audio = Analysis.AudioEnvelope()
            samples.withUnsafeBufferPointer { audio.append(samples: $0, sourceTime: 12) }
            var bed = Analysis.EngineBed()
            return !bed.events(frames: audio.frames, in: 0..<1, confidence: race,
                               background: 0.9, rate: 1, pitch: audio.pitch, motor: .init(race: race)).isEmpty
        }
        #expect(!audible(false, race: 0.41))
        #expect(!audible(true, race: 0))
        #expect(audible(true, race: 0.41))
    }

    @Test func passingCarUnderMusicStillNeedsPhysicalMotion() {
        typealias Analysis = PlaybackHapticAnalysis
        var frames = sceneFrames(count: 180) { time in
            let level = 0.016 + 0.20 * max(0, 1 - abs(time - 0.44) / 0.34)
            return (level, level * 0.42, level * 0.14)
        }
        func pass(_ motor: Analysis.MotorCues) -> Bool {
            var renderer = Analysis.SceneRenderer()
            let output = renderer.render(detections: [], bed: [], shifts: [], frames: frames, in: 0..<0.90,
                                         matches: [], rate: 1, engine: true, background: 0.82, music: 0.82,
                                         motorPass: motor.passingSource)
            return output.compactMap(contour).contains { $0.texture == .pass }
        }
        let car = Analysis.MotorCues(race: 0.64, passing: 0.45)
        #expect(!pass(car))
        for index in frames.indices {
            let pan = Float(min(1, max(-1, (frames[index].time - 0.44) * 6)))
            frames[index].spatial = .init(pan: pan, bassPan: pan, treblePan: pan, lfe: 0, lfeBed: 0.006)
        }
        #expect(!pass(.init(passing: 0.45)))
        #expect(pass(car))
    }
}

extension PlaybackHapticsTests {
    @Test func stereoDifferencePreservesSharedBassAndFindsOffCentreSound() throws {
        typealias Analysis = PlaybackHapticAnalysis
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let groups = Analysis.ChannelGroups(format: format)
        #expect(groups.hasStereoDifference && !groups.hasSeparateEffects)
        #expect(!Analysis.ChannelGroups(format: format, matchTapDownmix: true).hasStereoDifference)
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 7_200))
        pcm.frameLength = pcm.frameCapacity
        let p = try #require(pcm.floatChannelData)
        for i in 0..<7_200 {
            let t = Double(i) / 48_000
            let shared = Float(0.10 * sin(2 * .pi * 80 * t) + 0.15 * sin(2 * .pi * 600 * t))
            let local = Float(0.42 * sin(2 * .pi * 100 * t))
            p[0][i] = shared + ((2_400..<4_800).contains(i) ? local : 0)
            p[1][i] = shared + (i >= 4_800 ? local : 0)
        }
        let mix = try groups.mono(pcm, samples: p)
        let difference = try groups.mono(pcm, samples: p, effectsOnly: true)
        let mid = try #require(mix.floatChannelData?[0])
        let side = try #require(difference.floatChannelData?[0])
        #expect(mid[150] == p[0][150] && side[150] == 0)
        #expect(abs(side[2_520] - 0.21) < 0.00001)
        #expect(abs(side[4_920] + 0.21) < 0.00001)
        var envelope = Analysis.AudioEnvelope()
        envelope.append(samples: UnsafeBufferPointer(start: side, count: 7_200),
                        sourceTime: 50, spatialSamples: p, channels: groups)
        let frames = envelope.frames
        #expect(!Analysis.hasDirectionalStereoSignal(frames, in: 0..<0.05))
        #expect(Analysis.hasDirectionalStereoSignal(frames, in: 0.05..<0.10))
        #expect(Analysis.hasDirectionalStereoSignal(frames, in: 0.10..<0.15))
        #expect((frames[16].spatial?.bassPan ?? 0) < -0.18)
        #expect((frames[26].spatial?.bassPan ?? 0) > 0.18)
        #expect(frames.allSatisfy { $0.spatial?.lfe == 0 && $0.spatial?.centre == 0 })
    }

    @Test func stereoWidthAloneDoesNotEstablishDirection() {
        var frames = sceneFrames(count: 100) { _ in (0.32, 0.14, 0.08) }
        for i in frames.indices {
            frames[i].spatial = .init(pan: 0, bassPan: 0, treblePan: 0, lfe: 0, lfeBed: 0.006)
        }
        frames[42].spatial = .init(pan: -0.9, bassPan: -0.9, treblePan: -0.9, lfe: 0, lfeBed: 0.006)
        #expect(!PlaybackHapticAnalysis.hasDirectionalStereoSignal(frames, in: 0..<0.50))
    }

    @Test func centreOverridesWideScoreButNotSpeechOrAnIsolatedMusicalLabel() {
        var car = PlaybackHapticAnalysis.MotorCues(race: 0.72, rev: 0.61, passing: 0.38, generic: 0.51)
        #expect(car.canIsolate(over: 0.12, background: 0.86, localMusic: 0.27))
        car.speech = 0.82
        #expect(!car.canIsolate(over: 0.12, background: 0.86, localMusic: 0.27))
        let solo = PlaybackHapticAnalysis.MotorCues(race: 0.45, passing: 0.26)
        #expect(!solo.canIsolate(over: 0.07, background: 0.83, localMusic: 0.74))
    }

    @Test func carApproachNeedsRelativeMotionNotABoostOnAllChannels() throws {
        typealias A = PlaybackHapticAnalysis
        func pass(follows: Bool) -> [PlaybackHapticEvent] {
            var frames = sceneFrames(count: 200) { _ in (0.12, 0.04, 0.02) }
            for i in frames.indices {
                let centre = max(0.035, 0.29 - abs(frames[i].time - 0.43) * 0.92)
                let room = follows ? centre : 0.11
                frames[i].spatial = .init(pan: 0, bassPan: 0, treblePan: 0, lfe: 0, lfeBed: 0.006,
                                          front: room, surround: room * 0.5, centre: centre)
            }
            return A.SceneRenderer.centredPass(frames, in: 0..<1, after: -.infinity, rate: 1)
        }
        let events = pass(follows: false)
        let first = try #require(events.first)
        #expect(first.isPass && first.sourceTime < 12.43)
        #expect(events.dropFirst().allSatisfy { $0.isContinuation })
        #expect(pass(follows: true).isEmpty)
        let generic = PlaybackHapticEvent(sourceTime: first.sourceTime - 0.04, kind: .vehicle, intensity: 0.9)
        #expect(PlaybackHapticTimeline.prefers(first, over: generic))
        #expect(!PlaybackHapticTimeline.prefers(generic, over: first))
    }

    @Test func spatialFireUsesStrongestCrestAndRejectsAnUnconfirmedRhythm() throws {
        typealias A = PlaybackHapticAnalysis
        var frames = sceneFrames(count: 200) { _ in (0.08, 0.03, 0.012) }
        let attacks = [60, 74, 91]
        for i in frames.indices {
            let peak = attacks.contains(i)
            let weak = i == 56
            frames[i].spatial = .init(pan: 0, bassPan: 0, treblePan: -0.5, lfe: 0, lfeBed: 0.006,
                                      sidePeak: peak ? 0.43 : weak ? 0.12 : 0.05,
                                      sideHigh: peak ? 0.16 : weak ? 0.045 : 0.01)
        }
        var scene = A.FireScene()
        var hits = [A.Detection]()
        scene.resolve(&hits, in: frames, window: 0..<1, mix: .init(boom: 0.9), after: nil, rate: 1)
        #expect(hits.isEmpty)
        let mix = A.BlastCues(boom: 0.88, gun: 0.59), fx = A.BlastCues(gun: 0.49)
        scene.resolve(&hits, in: frames, window: 0..<1, mix: mix, effects: fx, after: nil, rate: 1)
        let first = try #require(hits.first)
        #expect(hits.count == 1)
        #expect(first.event.pan == -0.5)
        let taps = try crackStrikes(in: first.event)
        #expect(taps.count == 3)
        for (tap, index) in zip(taps, attacks) {
            #expect(abs(first.event.sourceTime + tap.offset - frames[index].sourceTime) < 0.001)
        }
        hits.removeAll()
        scene.resolve(&hits, in: frames, window: 0.25..<1.25, mix: mix, effects: fx, after: first, rate: 1)
        #expect(hits.isEmpty)
        scene = A.FireScene()
        scene.resolve(&hits, in: frames, window: 0..<1, mix: .init(boom: 0.8, gun: 0.21), after: nil, rate: 1)
        #expect(hits.isEmpty)
    }

    @Test func salvoKeepsItsOnsetsWhenASecondWindowFindsABlast() throws {
        typealias E = PlaybackHapticEvent
        let shot = E(sourceTime: 50, kind: .crack, intensity: 0.82,
                     shape: .strikes([0, 0.055, 0.122, 0.192].map { .init(offset: $0, level: 1) }))
        let body = E(sourceTime: 50, kind: .blast, intensity: 0.71, shape: .contour(
            .init(texture: .shock, isContinuation: false, duration: 0.30,
                  levels: [1, 0.9, 0.78, 0.62, 0.48, 0.33, 0.23], sharpness: [0.42, 0.28],
                  taps: [.init(offset: 0, level: 1), .init(offset: 0.26, level: 0.40)])))
        for pair in [[shot, body], [body, shot]] {
            var timeline = PlaybackHapticTimeline()
            for item in pair { timeline.enqueue([item], generation: 0, sourceTime: 42, rate: 1) }
            #expect(timeline.pendingAccents.count == 2)
            timeline.invalidate()
            #expect(timeline.next(sourceTime: 50, rate: 1) == nil)
        }
        let mix = PlaybackHapticMix.lowBody(body, accents: [shot], rate: 1)
        let wave = try #require(contour(mix))
        #expect(wave.taps.count == 1 && wave.taps[0].offset == 0.26)
        #expect((wave.levels.first ?? 1) < 0.5)
        #expect(wave.levels.last == 0.23)
        #expect(try PlaybackHapticPattern.make(for: mix, rate: 1).duration > 0.29)
    }

    @Test func discreteBassNeedsABodyAndChangesForceAboveTheLocalFloor() throws {
        typealias A = PlaybackHapticAnalysis
        func sample(_ indices: Range<Int>) -> [A.Frame] {
            var frames = sceneFrames(count: 200) { _ in (0.25, 0.046, 0.018) }
            for i in frames.indices {
                frames[i].spatial = .init(pan: 0, bassPan: 0, treblePan: 0,
                                          lfe: indices.contains(i) ? 0.36 : 0.012, lfeBed: 0.014)
            }
            return frames
        }
        let frames = sample(70..<80)
        let hit = try #require(A.LowImpact.strongest(frames, in: 0..<1))
        #expect(hit.start == 70)
        #expect(A.LowImpact.strongest(sample(70..<71), in: 0..<1) == nil)
        #expect(A.LowImpact.strongest(sample(0..<200), in: 0.3..<1) == nil)
        #expect(A.LowImpact.force(frames[hit.peak], lowExcess: hit.excess) > A.LowImpact.force(frames[23]))
    }

    @Test func roughSurfaceIsDistinctAndKeepsItsTimingWhenDuckedOrTrimmed() throws {
        typealias A = PlaybackHapticAnalysis
        let times = [0.105, 0.175, 0.290, 0.345]
        let frames = sceneFrames(count: 120) { t in
            if times.contains(where: { abs($0 - t) < 0.002 }) { return (0.10, 0.032, 0.046) }
            return (0.025, 0.013, 0.005)
        }
        let road = try #require(A.SceneRenderer.roughSurface(frames, in: 0..<0.6, after: -.infinity, rate: 1))
        let hit = PlaybackHapticEvent(sourceTime: 12.175, kind: .impact, intensity: 0.70)
        let mixed = try #require(PlaybackHapticMix.roadTexture(road, accents: [hit], rate: 1))
        guard case .strikes(let taps) = mixed.shape else {
            Issue.record("Missing road taps")
            return
        }
        #expect(taps.count == 4 && taps.allSatisfy { ($0.sharpness ?? 0) > 0.60 })
        #expect(taps[1].level < taps[3].level)
        var queue = PlaybackHapticTimeline()
        queue.enqueue([mixed], generation: 0, sourceTime: 12.27, rate: 1)
        guard case .play(let remnant) = queue.next(sourceTime: 12.27, rate: 1),
              case .strikes(let remaining) = remnant.shape else {
            Issue.record("Unplayed surface was discarded")
            return
        }
        #expect(abs(remnant.sourceTime - 12.290) < 0.001)
        #expect(remaining.first?.sharpness == taps[2].sharpness)
        #expect(A.SceneRenderer.roughSurface(frames, in: 0..<0.26, after: -.infinity, rate: 1) == nil)
    }

    @Test func rotorTracksSurroundModulationAndNeverStartsOnPeriodicityAlone() throws {
        typealias A = PlaybackHapticAnalysis
        var frames = sceneFrames(count: 360) { _ in (0.11, 0.035, 0.02) }
        for i in frames.indices {
            let rear = 0.080 + 0.031 * cos(2 * .pi * 20 * frames[i].time)
            frames[i].spatial = .init(pan: 0, bassPan: 0, treblePan: 0, lfe: 0, lfeBed: 0.01,
                                      front: 0.12, surround: rear, centre: 0.05)
        }
        var rotor = A.Rotor()
        #expect(rotor.events(frames: frames, in: 0..<1, confidence: 0.20, rate: 1, background: 0).isEmpty)
        rotor = .init()
        #expect(rotor.events(frames: frames, in: 0..<1, confidence: 0.71, rate: 1, background: 0).isEmpty)
        let events = rotor.events(frames: frames, in: 0.5..<1.5, confidence: 0.9, rate: 1,
                                  background: 0, corroborated: true)
        #expect(abs(rotor.frequency - 20) < 0.1)
        #expect(events.first?.sourceTime == 12)
    }

    @Test func isolatedPartialsTrackAnEngineButRejectSharedMusicAndMissingHistory() throws {
        typealias A = PlaybackHapticAnalysis
        var centre = A.EnginePitchHistory(), sides = A.EnginePitchHistory()
        let analyzer = try #require(A.MotorSpectrum())
        #expect(analyzer.track(centre: centre, sides: sides, end: 0.1) == nil)
        for i in 0..<4_000 {
            let time = Double(i) / 4_000
            let phase = Double.pi * 2 * time * (210 + 30 * time)
            let music = 0.05 * sin(Double.pi * 2 * time * 67)
            centre.append(Float(0.06 * sin(phase * 3) + 0.042 * sin(phase * 5) + music))
            sides.append(Float(music))
        }
        let track = try #require(analyzer.track(centre: centre, sides: sides, end: 1))
        #expect(track.start < 248 && track.start > 230)
        #expect(track.end > 257 && track.end < 272)
        #expect(track.count >= 8)
        #expect(analyzer.track(centre: centre, sides: centre, end: 1) == nil)
        #expect(A.EngineTone.follow([[.init(hz: 242, level: 0.2)]]) == nil)
    }

    @Test func mixedEngineCannotStartOrRenewItselfOnHarmonicsOrBass() {
        typealias A = PlaybackHapticAnalysis
        let vehicle = A.MotorCues(race: 0.73, rev: 0.49)
        var frames = sceneFrames(count: 1_600) { _ in (0.12, 0.044, 0.02) }
        for i in frames.indices {
            frames[i].spatial = .init(pan: 0, bassPan: 0, treblePan: 0, lfe: 0.045, lfeBed: 0.031,
                                      front: 0.09, surround: 0.055, centre: 0.11)
        }
        var engine = A.EngineBed()
        func feed(_ end: Double, anchored: Bool = false, tracking: Bool = true) -> [PlaybackHapticEvent] {
            let window = (end - 1)..<end
            let cue = anchored ? vehicle : A.MotorCues()
            var evidence = A.RoadEvidence(frames: frames.filter { $0.time < end }, in: window,
                                          mix: cue, effects: nil, centre: cue, centreMusic: 0.54)
            if tracking { evidence.tone = .init(start: 165, end: 171, strength: 0.042, count: 8) }
            return engine.events(frames: frames, in: window, confidence: cue.specific,
                                 background: 0.8, rate: 1, motor: cue, music: 0.8, evidence: evidence)
        }
        #expect(feed(1).isEmpty)
        #expect(!feed(1.5, anchored: true).isEmpty)
        #expect(!feed(2, tracking: false).isEmpty)
        #expect(engine.confirmation == "coast")
        for t in stride(from: 2.5, through: 5.0, by: 0.5) { _ = feed(t) }
        #expect(engine.confirmation == "partials")
        for t in stride(from: 5.5, through: 6.5, by: 0.5) { _ = feed(t) }
        #expect(!engine.isPresent)
        #expect(feed(7).isEmpty)
        #expect(engine.confirmation == "none")
        let speech = A.RoadEvidence(frames: frames, in: 7..<8, mix: .init(), effects: nil,
                                    centre: .init(speech: 0.94), centreMusic: 0.08)
        #expect(!speech.canTrack && !speech.masked && !speech.allowPickup)
    }

    @Test func risingMotorKeepsHeadroomInLoudMixes() {
        let response = PlaybackHapticAnalysis.EngineBed.driveLevel(energy:)
        #expect(response(0.01) == 0)
        #expect(abs(response(0.056) - 0.418) < 0.001)
        #expect(response(0.11) < response(0.18))
        #expect(response(0.18) < response(0.32))
        #expect(response(0.32) < 1)
    }

    @Test func isolatedContactsNeedEitherPairedLabelsOrIndependentCollisionEvidence() throws {
        typealias A = PlaybackHapticAnalysis
        var frames = sceneFrames(count: 200) { t in
            abs(t - 0.325) < 0.002 ? (0.32, 0.11, 0.09) : (0.035, 0.015, 0.008)
        }
        for i in frames.indices {
            let contact = i == 65
            frames[i].spatial = .init(pan: 0, bassPan: 0, treblePan: -0.5, lfe: 0, lfeBed: 0.01,
                                      sidePeak: contact ? 0.26 : 0.04, sideHigh: contact ? 0.072 : 0.007)
        }
        let labels = ["door_slam", "thump_thud", "glass_breaking"]
        let cues = A.classifyWindow([(labels[0], 0.36), (labels[2], 0.62), (labels[1], 0.24)],
                                    labels: A.supportedLabels(in: labels)).blast
        func detect(_ mix: A.BlastCues, effects: A.BlastCues = .init(), moving: Bool = false,
                    previous: [PlaybackHapticEvent.Kind: A.Detection] = [:]) -> A.Detection? {
            A.Contact.detect(in: frames, window: 0..<1, mix: mix, effects: effects, centre: .init(),
                             moving: moving, after: previous, rate: 1)
        }
        #expect(detect(.init(contact: 0.89)) == nil)
        #expect(detect(.init(competing: 0.78, contact: 0.8, secondary: 0.72)) == nil)
        #expect(cues.contact == 0.62 && cues.secondary == 0.36)
        let glass = try #require(detect(cues))
        #expect(glass.event.kind == .shatter)
        #expect(glass.event.sourceTime == frames[65].sourceTime)
        #expect(detect(cues, previous: [.shatter: glass]) == nil)
        let clink = PlaybackHapticEvent(sourceTime: glass.event.sourceTime, kind: .sound(.glassClink), intensity: 1)
        #expect(PlaybackHapticTimeline.prefers(glass.event, over: clink))
        #expect(!PlaybackHapticTimeline.prefers(clink, over: glass.event))
        let blast = A.BlastCues(boom: 0.32, artillery: 0.33)
        #expect(detect(blast, moving: true) == nil)
        #expect(detect(blast, effects: blast) == nil)
        #expect(detect(blast, effects: blast, moving: true)?.event.kind == .impact)
        frames[65].spatial = nil
        #expect(detect(cues) == nil)
    }

    @Test func cabinAloneCannotEstablishRoadTexture() {
        typealias A = PlaybackHapticAnalysis
        var frames = sceneFrames(count: 156) { _ in (0.15, 0.09, 0.06) }
        let event = PlaybackHapticEvent(sourceTime: 12.1, kind: .vehicle, intensity: 0.45,
                                         shape: .strikes([.init(offset: 0, level: 1),
                                                          .init(offset: 0.08, level: 1),
                                                          .init(offset: 0.16, level: 1)]))
        for rear in [0.008, 0.075] {
            for i in frames.indices {
                frames[i].spatial = .init(pan: 0, bassPan: 0, treblePan: 0, lfe: 0.017, lfeBed: 0.01,
                                          front: 0.09, surround: rear, centre: 0.19)
            }
            #expect(A.SceneRenderer.spatialSupport(event, in: frames) == (rear > 0.05))
        }
    }

    @Test func sprayNeedsVehicleAndLiquidCuesAndCannotFollowTheDialogue() throws {
        typealias A = PlaybackHapticAnalysis
        var frames = sceneFrames(count: 610) { t in
            (0.095...0.45).contains(t.truncatingRemainder(dividingBy: 1))
                ? (0.15, 0.04, 0.076) : (0.034, 0.018, 0.008)
        }
        for i in frames.indices {
            frames[i].spatial = .init(pan: 0, bassPan: 0, treblePan: 0, lfe: 0.01, lfeBed: 0.012,
                                      front: 0.09, surround: 0.06, centre: 0.105, surroundHigh: 0.025)
        }
        func wet(_ cue: A.MotorCues) -> Bool {
            A.RoadEvidence(frames: Array(frames.prefix(200)), in: 0..<1, mix: cue, effects: nil,
                           centre: .init(), centreMusic: 0.2).spray
        }
        #expect(!wet(.init(truck: 0.55, water: 0.27)))
        #expect(!wet(.init(water: 0.9)))
        #expect(wet(.init(splash: 0.61, water: 0.49)))
        var renderer = A.SceneRenderer()
        func spray(_ end: Double, wet: Bool, speech: Double) -> [PlaybackHapticEvent] {
            renderer.render(detections: [], bed: [], shifts: [], frames: frames, centreFrames: frames,
                            in: (end - 1)..<end, matches: [], rate: 1, engine: true, background: 0.7,
                            music: 0.4, centreSpeech: speech, wet: wet)
        }
        let first = try #require(spray(1, wet: true, speech: 0).first)
        #expect(first.kind == .sound(.splash))
        #expect(spray(2, wet: false, speech: 0.9).isEmpty)
        #expect(spray(3, wet: false, speech: 0).isEmpty)
    }

    @Test func wheelspinAndRollingLayersCannotSupplyTheirOwnVehicleEvidence() {
        typealias A = PlaybackHapticAnalysis
        var frames = sceneFrames(count: 2050) { _ in (0.16, 0.052, 0.03) }
        for i in frames.indices {
            frames[i].spatial = .init(pan: 0, bassPan: 0, treblePan: 0, lfe: 0.047, lfeBed: 0.03,
                                      front: 0.09, surround: 0.047, centre: 0.11)
        }
        for firing in [true, false] {
            var bed = A.EngineBed()
            func feed(_ end: Double, start: Bool = false) {
                let w = (end - 1)..<end
                let cue = start ? A.MotorCues(race: 0.76, rev: 0.42, skid: 0.70) : A.MotorCues()
                let source = frames.filter { $0.time < end }
                let context = A.RoadEvidence(frames: source, in: w, mix: cue, effects: nil,
                                             centre: .init(truck: firing ? 0 : 0.45), centreMusic: 0.2)
                _ = bed.events(frames: source, in: w, confidence: cue.specific,
                               background: 0.3, rate: 1, motor: cue, evidence: context, loudAction: firing)
            }
            feed(1)
            #expect(!bed.isPresent)
            feed(1.5, start: true)
            for x in stride(from: 2.0, through: 5.0, by: 0.5) { feed(x) }
            #expect(bed.confirmation == (firing ? "underAction" : "rolling"))
            for x in stride(from: 5.5, through: 10.0, by: 0.5) { feed(x) }
            #expect(!bed.isPresent)
        }
    }

    @Test func dryAndWeightedShotsKeepTheirMeasuredTextureWhenJoinedAndTrimmed() throws {
        typealias A = PlaybackHapticAnalysis
        let first = 60, second = 76
        var frames = sceneFrames(count: 200) { _ in (0.12, 0.015, 0.03) }
        for i in frames.indices {
            let heavy = (second..<(second + 5)).contains(i)
            frames[i].spatial = .init(pan: 0, bassPan: 0, treblePan: -0.5,
                                      lfe: heavy ? 0.29 : 0.02, lfeBed: 0.02, centre: 0.08,
                                      sidePeak: (i == first || heavy) ? 0.3 : 0.03,
                                      sideHigh: i == first ? 0.21 : 0.03)
        }
        func shot(_ index: Int) -> PlaybackHapticEvent? {
            let attack = A.CrackAttack(start: index, peak: index, intensity: 0.8)
            return A.groupCracks([attack], in: frames, after: nil, rate: 1).first?.event
        }
        let light = try #require(shot(first))
        let weight = try #require(shot(second))
        let dryTaps = try crackStrikes(in: light)
        let heavyTaps = try crackStrikes(in: weight)
        let lightTexture = try #require(dryTaps.first?.sharpness)
        let weightTexture = try #require(heavyTaps.first?.sharpness)
        #expect(lightTexture > weightTexture + 0.15)
        let dry = try PlaybackHapticPattern.make(for: light, rate: 1)
        let low = try PlaybackHapticPattern.make(for: weight, rate: 1)
        #expect(low.duration > dry.duration && low.duration < A.minimumCrackGap)
        let pair = try #require(PlaybackHapticTimeline.join(light, weight, rate: 1))
        let taps = try crackStrikes(in: pair)
        #expect(taps.map(\.sharpness) == [lightTexture, weightTexture])
        var timeline = PlaybackHapticTimeline()
        timeline.enqueue([pair], generation: 0, sourceTime: weight.sourceTime - 0.012, rate: 1)
        guard case .play(let remnant) = timeline.next(sourceTime: weight.sourceTime - 0.01, rate: 1) else {
            Issue.record("Missing remaining attack")
            return
        }
        let final = try crackStrikes(in: remnant)
        #expect(final.count == 1 && final[0].sharpness == weightTexture)
        #expect(abs(remnant.sourceTime - weight.sourceTime) < 0.001)
    }

    @Test func aSingleAmbiguousProjectionCannotCreateOrExtendAutomaticFire() throws {
        typealias A = PlaybackHapticAnalysis
        var frames = sceneFrames(count: 300) { _ in (0.08, 0.03, 0.012) }
        for i in frames.indices {
            let peak = [65, 81, 93, 204, 219].contains(i)
            frames[i].spatial = .init(pan: 0, bassPan: 0, treblePan: 0, lfe: 0, lfeBed: 0.006,
                                      sidePeak: peak ? 0.41 : 0.05, sideHigh: peak ? 0.19 : 0.01)
        }
        var scene = A.FireScene()
        let event = PlaybackHapticEvent(sourceTime: 12.35, kind: .crack, intensity: 0.68)
        var hits = [A.Detection(event: event, frameTime: 0.35)]
        scene.resolve(&hits, in: frames, window: 0..<1, mix: .init(gun: 0.08),
                      effects: .init(gun: 0.74, artillery: 0.62), after: nil, rate: 1, engine: true)
        let first = try #require(hits.first)
        #expect(hits.count == 1)
        #expect(try crackStrikes(in: first.event).count == 1)
        hits.removeAll()
        scene.resolve(&hits, in: frames, window: 0.5..<1.5, mix: .init(gun: 0.24),
                      effects: .init(gun: 0.26, artillery: 0.42), after: first, rate: 1)
        #expect(hits.isEmpty)
    }

    @Test func roughSurfaceCanOutlastMotionByOneHopButNotSpeechOrEngineStop() {
        typealias A = PlaybackHapticAnalysis
        func hasRoad(onset: Double, engine: Bool = true, speech: Double = 0) -> Bool {
            let peaks = [onset, onset + 0.070, onset + 0.185, onset + 0.240]
            var frames = sceneFrames(count: 405) { t in
                peaks.contains(where: { abs($0 - t) < 0.002 })
                    ? (0.10, 0.012, 0.046) : (0.025, 0.013, 0.005)
            }
            for i in frames.indices {
                frames[i].spatial = .init(pan: 0, bassPan: 0, treblePan: 0,
                    lfe: 0.03, lfeBed: 0.012, front: 0.11, surround: 0.08, centre: 0.09)
            }
            var scene = A.SceneRenderer()
            for end in [1.0, 1.5, 2.0] {
                let events = scene.render(detections: [], bed: [], shifts: [], frames: frames,
                    centreFrames: frames, in: (end - 1)..<end, matches: [], rate: 1,
                    engine: end == 1 || engine, background: 0.25, music: 0.1,
                    centreSpeech: end == 1 ? 0 : speech, roadMotion: end == 1)
                if events.contains(where: { $0.isRoadTexture }) { return true }
            }
            return false
        }
        #expect(hasRoad(onset: 1.105))
        #expect(!hasRoad(onset: 1.605))
        #expect(!hasRoad(onset: 1.105, engine: false))
        #expect(!hasRoad(onset: 1.105, speech: 0.65))
    }

    @Test func delayedRotorLabelOnlyRecoversTheSameMeasuredPulseTrain() {
        typealias A = PlaybackHapticAnalysis
        func trace(phase: Double = 0, joint: Bool = true, reset: Bool = false,
                   cadence: Double = 17, speed: Double = 1) -> [PlaybackHapticEvent] {
            var frames = sceneFrames(count: 1500) { t in
                let sounding = t < 2 || t >= 3.5
                let hz = t < 2 ? cadence : 17
                let wave = sounding ? 0.024 * cos(2 * .pi * hz * t) : 0
                return (0.12, 0.053, 0.045 + wave)
            }
            for i in frames.indices {
                let t = frames[i].time
                let hz = t < 2 ? cadence : 17
                let front = 0.035 + 0.02 * cos(2 * .pi * (t * hz + phase))
                frames[i].spatial = .init(pan: 0, bassPan: 0, treblePan: 0,
                                         lfe: 0.015, lfeBed: 0.008, frontHigh: front)
            }
            var rotor = A.Rotor()
            var events = [PlaybackHapticEvent]()
            for end in stride(from: 1.0, through: 7.0, by: 0.5) {
                if reset && end == 5 { rotor = .init() }
                let confirmed = end >= 6.5
                let rows = rotor.events(frames: frames, in: (end - 1)..<end,
                    confidence: confirmed ? 0.87 : 0.14, rate: speed, background: 0.1,
                    corroborated: confirmed, centre: frames, jointLabel: joint && end >= 4.5)
                if end < 7 { #expect(rows.isEmpty) }
                events += rows
            }
            #expect(events.allSatisfy { $0.isRotor })
            return events.filter { $0.sourceTime < 17.5 - 0.001 }
        }

        let recovered = trace()
        #expect(recovered.contains { $0.sourceTime < 14 })
        #expect(!recovered.contains { (14.3..<15.2).contains($0.sourceTime) })
        #expect(recovered.allSatisfy { $0.intensity < 0.34 })
        #expect(!trace(cadence: 20).contains { $0.sourceTime < 14 })
        #expect(!trace(reset: true).contains { $0.sourceTime < 14 })
        #expect(trace(phase: 0.25).isEmpty)
        #expect(trace(joint: false).isEmpty)
        #expect(trace(speed: 0.5).isEmpty)

        var queue = PlaybackHapticTimeline()
        queue.enqueue(recovered, generation: 0, sourceTime: 18, rate: 1)
        let next = queue.next(sourceTime: 18, rate: 1)
        #expect(next == nil)
    }

    @Test func measuredPassCanShareASeparateSkidAndTakesPriorityOverItsTail() {
        typealias E = PlaybackHapticEvent
        typealias Q = PlaybackHapticTimeline
        func layer(_ kind: E.Kind, _ t: Double, tail: Bool = false) -> E {
            let wave = E.Contour(texture: kind == .skid ? .skid : .pass, isContinuation: tail,
                                 duration: 0.25, levels: [0.2, 0.65, 0.4],
                                 sharpness: [0.2, 0.3, 0.5], taps: [])
            return E(sourceTime: t, kind: kind, intensity: kind == .skid ? 0.7 : 0.48,
                     shape: .contour(wave))
        }
        let pass = layer(.vehicle, 1)
        let skid = layer(.skid, 1.11)
        let tail = layer(.skid, 0.90, tail: true)
        let generic = E(sourceTime: 0.83, kind: .engine, intensity: 0.78)
        #expect(Q.conflicts(pass, layer(.skid, 1.031), rate: 1))
        #expect(!Q.conflicts(pass, skid, rate: 1))
        #expect(!Q.conflicts(skid, pass, rate: 1))
        #expect(Q.prefers(pass, over: tail))
        #expect(!Q.prefers(tail, over: pass))
        #expect(Q.prefers(pass, over: generic))
        #expect(!Q.prefers(generic, over: pass))
        var queue = Q()
        queue.enqueue([skid, pass], generation: 0, sourceTime: 0.8, rate: 1)
        #expect(queue.pendingAccents == [pass, skid])
    }

    @Test func continuousVehicleContactKeepsAttackAndProtectsSalvos() {
        typealias A = PlaybackHapticAnalysis
        func response(body: Double = 0.18, fire: Bool = false, hole: Bool = false,
                      lfe: Bool = false, previous: Bool = false) -> [PlaybackHapticEvent] {
            var frames = sceneFrames(count: 80) { _ in (0.32, 0.16, 0.09) }
            for i in frames.indices {
                frames[i].spatial = .init(pan: nil, bassPan: nil, treblePan: nil,
                                          lfe: lfe && i == 34 ? 0.23 : 0, lfeBed: 0.006,
                                          centre: hole && (23...32).contains(i) ? 0.02 : 0.21)
            }
            let crack = PlaybackHapticEvent(sourceTime: 12.1, kind: .crack, intensity: 0.59,
                shape: fire ? .strikes([.init(offset: 0, level: 1), .init(offset: 0.06, level: 0.6)]) : nil, pan: -0.5)
            let blast = PlaybackHapticEvent(sourceTime: 12 + body, kind: .blast, intensity: 0.83)
            var hits = [A.Detection(event: crack, frameTime: 0.1), A.Detection(event: blast, frameTime: body)]
            let prior = previous ? A.Detection(event: crack, frameTime: 0.025) : nil
            A.Contact.combineBody(&hits, in: frames, lastCrack: prior, lastImpact: nil, rate: 1)
            return hits.map(\.event)
        }
        let contact = response()
        #expect(contact.map(\.kind) == [.impact])
        #expect(contact.first?.sourceTime == 12.1)
        #expect(contact.first?.intensity == 0.83)
        #expect(contact.first?.pan == -0.5)
        for two in [response(fire: true), response(hole: true), response(lfe: true),
                    response(previous: true), response(body: 0.3)] {
            #expect(two.map(\.kind) == [.crack, .blast])
        }
    }

    @Test func louderMusicAfterMotorCannotRevItsRelease() throws {
        typealias A = PlaybackHapticAnalysis
        let frames: [A.Frame] = (0..<500).map { i in
            let time = Double(i) * A.AudioEnvelope.frameDuration
            let level = time < 1 ? 0.068 : 0.47
            return .init(time: time, sourceTime: 10 + time, level: level, bass: level * 0.4,
                         treble: level * 0.25, levelBed: level, bassBed: level * 0.4,
                         trebleBed: level * 0.25, edge: 1)
        }
        for speed in [0.5, 1, 2] {
            var bed = A.EngineBed()
            let drive = bed.events(frames: frames, in: 0..<1, confidence: 0.87, background: 0.2, rate: speed)
            let last = try #require(drive.last)
            let initial = try #require(engineBedLevels(in: last).last)
            let tail = bed.events(frames: frames, in: 0.5..<2.5, confidence: 0,
                                  background: 0.88, rate: speed, music: 0.88)
            let values = try tail.flatMap { try engineBedLevels(in: $0) }
            #expect(initial > 0.10)
            #expect(values.first == initial)
            #expect(zip(values, values.dropFirst()).allSatisfy { $0 >= $1 })
            #expect((values.last ?? 1) < initial * 0.25)
            #expect(!bed.isPresent && bed.shifts.isEmpty)
        }
    }
}
