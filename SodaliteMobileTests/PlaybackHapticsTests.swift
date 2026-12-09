import AVFoundation
import CoreHaptics
import Foundation
import SoundAnalysis
import Testing
import UIKit
@testable import Mediaflow

@MainActor
struct PlaybackHapticsTests {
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

    @Test func originalPatternsKeepTheirDuration() throws {
        let durations: [(PlaybackHapticEvent.Kind, Double)] = [
            (.impact, 0), (.crack, 0.045), (.shatter, 0.135), (.blast, 0.36),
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
        #expect(PlaybackHapticSound.allCases.count == 30)
        #expect(labels.count == 49)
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
        #expect(abs(PlaybackHapticStrength.strong.intensity(for: 0.6) - 0.81) < 0.001)
        #expect(PlaybackHapticStrength.strong.intensity(for: 0.9) == 1)
    }

    @Test func distinctiveLabelsRequireMatchingAudioFeatures() {
        let models = ["vehicle_skidding", "engine_accelerating_revving", "glass_breaking"]
        let labels = PlaybackHapticAnalysis.supportedLabels(in: models)
        let candidates = PlaybackHapticAnalysis.rankedMatches([
            (identifier: models[0], confidence: 0.91),
            (identifier: models[1], confidence: 0.76)
        ], labels: labels)
        #expect(candidates.map(\.kind) == [.skid, .engine])

        let bass = pcmEnvelope(frequency: 80)
        let treble = pcmEnvelope(frequency: 2_300)
        #expect(PlaybackHapticAnalysis.confirmEvent(matches: candidates, frames: bass)?.event.kind == .engine)
        #expect(PlaybackHapticAnalysis.confirmEvent(matches: candidates, frames: treble)?.event.kind == .skid)

        let glass = PlaybackHapticAnalysis.rankedMatches([(identifier: models[2], confidence: 0.9)], labels: labels)
        #expect(PlaybackHapticAnalysis.confirmEvent(matches: glass, frames: bass) == nil)
        let shatter = PlaybackHapticAnalysis.confirmEvent(matches: glass, frames: treble)?.event
        #expect(shatter?.kind == .shatter)
        #expect(shatter?.sourceTime == 12.1)
    }

    @Test func backgroundMusicRejectsWeakerEffectLabels() {
        let labels = PlaybackHapticAnalysis.supportedLabels(in: ["thump_thud", "glass_breaking", "engine_starting", "fireworks"])
        let matches = PlaybackHapticAnalysis.rankedMatches([
            (identifier: "music", confidence: 0.91),
            (identifier: "glass_breaking", confidence: 0.67),
            (identifier: "engine_starting", confidence: 0.72),
            (identifier: "fireworks", confidence: 0.89)
        ], labels: labels)
        #expect(matches.isEmpty)
    }

    @Test func footstepPatternRequiresCadenceAndStartsAtTheFirstStrike() throws {
        let labels = PlaybackHapticAnalysis.supportedLabels(in: ["person_running"])
        let matches = PlaybackHapticAnalysis.rankedMatches([(identifier: "person_running", confidence: 0.92)], labels: labels)
        #expect(PlaybackHapticAnalysis.confirmEvent(matches: matches, frames: pcmEnvelope(frequency: 80)) == nil)

        let rhythm = pcmEnvelope(frequency: 80, bursts: [4_800..<7_200, 16_800..<19_200])
        let confirmed = try #require(PlaybackHapticAnalysis.confirmEvent(matches: matches, frames: rhythm))
        #expect(confirmed.event.kind == .sound(.running))
        #expect(abs(confirmed.event.sourceTime - 12.1) < 0.015)
    }

    @Test func repeatingTransportLetsOtherSoundsThroughDuringItsCooldown() {
        let labels = PlaybackHapticAnalysis.supportedLabels(in: ["truck", "thump_thud"])
        let matches = PlaybackHapticAnalysis.rankedMatches([
            (identifier: "truck", confidence: 0.94),
            (identifier: "thump_thud", confidence: 0.80)
        ], labels: labels)
        let bass = pcmEnvelope(frequency: 80)
        #expect(PlaybackHapticAnalysis.confirmEvent(matches: matches, frames: bass)?.event.kind == .sound(.truck))
        #expect(PlaybackHapticAnalysis.confirmEvent(matches: matches, frames: bass,
                                                   lastSoundTimes: [.truck: -0.5])?.event.kind == .impact)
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
        #expect(timeline.next(sourceTime: 10, rate: 2) == .wait(event, seconds: 2))
        #expect(timeline.next(sourceTime: 14, rate: 0) == nil)
        #expect(timeline.next(sourceTime: 14, rate: 2) == .play(event))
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

    @Test func staleEventsDropAndNearbyImpactsMergeIntoOneBlast() {
        var timeline = PlaybackHapticTimeline()
        let early = PlaybackHapticEvent(sourceTime: 1, kind: .vehicle, intensity: 0.5)
        let impact = PlaybackHapticEvent(sourceTime: 5, kind: .impact, intensity: 0.5)
        let blast = PlaybackHapticEvent(sourceTime: 5.2, kind: .blast, intensity: 0.8)
        timeline.enqueue([early, impact, blast], generation: timeline.generation, sourceTime: 1, rate: 1)
        #expect(timeline.next(sourceTime: 5, rate: 1) == .wait(blast, seconds: blast.sourceTime - 5))
        #expect(timeline.next(sourceTime: blast.sourceTime, rate: 1) == .play(blast))
        timeline.removeFirst()
        #expect(timeline.next(sourceTime: 5.2, rate: 1) == nil)
    }
}
