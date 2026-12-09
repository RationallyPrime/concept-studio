import AVFoundation
import Foundation
@testable import ShotsMedia
import Testing

@Suite("Scene loudness")
struct SceneLoudnessTests {
    @Test func trimmedStereoMixKeepsItsKnownLevelAndTargets() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("loud head and tail.caf")
        try Self.toneFile(to: url)
        let source = AVURLAsset(url: url)
        let composition = AVMutableComposition()
        let track = try #require(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: 1))
        let original = try #require(try await source.loadTracks(withMediaType: .audio).first)
        let second = CMTime(value: 1, timescale: 1)
        try track.insertTimeRange(CMTimeRange(start: second, duration: second), of: original, at: .zero)
        let unchanged = try await SceneLoudness.measure(composition, target: .noChange)
        let peak = try #require(unchanged.beforePeakDB)
        let before = try #require(unchanged.beforeLUFS)
        // At 1 kHz a 0.1-amplitude sine in both channels is −20 dBFS sample peak and about −20 LUFS.
        #expect(abs(peak + 20) < 0.02)
        #expect(abs(before + 20) < 0.10)
        #expect(unchanged.gainDB == 0 && unchanged.afterLUFS == before && unchanged.afterPeakDB == peak)
        let sceneTarget = try await SceneLoudness.measure(composition, target: .minus16)
        #expect(try abs(#require(sceneTarget.afterLUFS) + 16) < 0.01)
        let streaming = try await SceneLoudness.measure(composition, target: .streaming)
        let broadcast = try await SceneLoudness.measure(composition, target: .broadcast)
        #expect(try abs(#require(streaming.afterLUFS) + 14) < 0.01)
        #expect(abs(streaming.gainDB - 6) < 0.1)
        #expect(try abs(#require(broadcast.afterLUFS) + 23) < 0.01)
        #expect(abs(broadcast.gainDB + 3) < 0.1)
    }

    @Test func absoluteAndRelativeGatesExcludeQuietBlocksButKeepLoudTransients() throws {
        var meter = ProgramLoudnessMeter()
        // Ten seconds of −60 dBFS tone passes the absolute gate but falls below the relative gate.
        Self.tone(amplitude: 0.001, frames: 480_000, meter: &meter)
        Self.tone(amplitude: 0.1, frames: 192_000, meter: &meter)
        meter.add(left: 0.95, right: -0.95)
        let result = meter.result(target: .streaming)
        #expect(try abs(#require(result.beforeLUFS) + 20) < 0.4)
        #expect(try abs(#require(result.beforePeakDB) - 20 * log10(0.95)) < 0.001)
        #expect(try abs(#require(result.afterPeakDB) + 1) < 0.001)
        #expect(result.gainDB < 0)
        #expect(try #require(result.afterLUFS) < -20)
        var quiet = ProgramLoudnessMeter()
        Self.tone(amplitude: 0.0001, frames: 48000, meter: &quiet)
        #expect(quiet.result(target: .broadcast).beforeLUFS == nil)
        #expect(quiet.result(target: .broadcast).gainDB == 0)
    }

    @Test func afterReadingMatchesMeasuringTheGainAdjustedSamples() throws {
        /// Bringing the quiet half above the absolute gate changes which blocks contribute.
        func program(scale: Double) -> ProgramLoudnessMeter {
            var meter = ProgramLoudnessMeter()
            Self.tone(amplitude: pow(10, -74.0 / 20) * scale, frames: 96000, meter: &meter)
            Self.tone(amplitude: pow(10, -66.0 / 20) * scale, frames: 96000, meter: &meter)
            return meter
        }
        let adjustment = program(scale: 1).result(target: .streaming)
        let measured = program(scale: pow(10, adjustment.gainDB / 20)).result(target: .noChange)
        #expect(try abs(#require(adjustment.afterLUFS) - #require(measured.beforeLUFS)) < 0.001)
        #expect(try abs(#require(adjustment.afterPeakDB) - #require(measured.beforePeakDB)) < 0.001)
        #expect(try #require(adjustment.afterLUFS) < -15)
    }

    @Test func silenceAndShortProgramsHaveNoIntegratedReading() async throws {
        var silence = ProgramLoudnessMeter()
        try silence.addSilence(frames: 48000)
        let zero = silence.result(target: .streaming)
        #expect(zero.beforePeakDB == nil && zero.afterPeakDB == nil)
        #expect(zero.beforeLUFS == nil && zero.afterLUFS == nil && zero.gainDB == 0)
        let noTrack = try await SceneLoudness.measure(AVMutableComposition(), target: .broadcast)
        #expect(noTrack.gainDB == 0 && noTrack.afterPeakDB == nil && noTrack.afterLUFS == nil)
        var short = ProgramLoudnessMeter()
        Self.tone(amplitude: 0.1, frames: 4800, meter: &short)
        let result = short.result(target: .streaming)
        #expect(result.beforePeakDB != nil && result.beforeLUFS == nil && result.gainDB == 0)
    }

    @Test func shortLoudSceneUsesPeakHeadroomWithoutUpwardNormalization() throws {
        var meter = ProgramLoudnessMeter()
        Self.tone(amplitude: 1, frames: 4800, meter: &meter)
        let original = meter.result(target: .noChange)
        #expect(original.beforeLUFS == nil && original.gainDB == 0 && original.afterPeakDB == 0)
        for target in [LoudnessTarget.streaming, .broadcast] {
            let result = meter.result(target: target)
            #expect(result.afterLUFS == nil)
            #expect(abs(result.gainDB + 1) < 0.001)
            #expect(try abs(#require(result.afterPeakDB) + 1) < 0.001)
        }
    }

    @Test func highPassAndShelfProduceFrequencyDependentLoudnessAtIdenticalPeak() throws {
        var bass = ProgramLoudnessMeter()
        var treble = ProgramLoudnessMeter()
        Self.tone(amplitude: 0.1, frequency: 25, frames: 48000, meter: &bass)
        Self.tone(amplitude: 0.1, frequency: 4000, frames: 48000, meter: &treble)
        let low = bass.result(target: .noChange)
        let high = treble.result(target: .noChange)
        #expect(try abs(#require(low.beforePeakDB) - #require(high.beforePeakDB)) < 0.01)
        #expect(try #require(low.beforeLUFS) < -30)
        #expect(try abs(#require(high.beforeLUFS) + 16.75) < 0.15)
    }

    private static func tone(
        amplitude: Double,
        frequency: Double = 1000,
        frames: Int,
        meter: inout ProgramLoudnessMeter
    ) {
        for index in 0 ..< frames {
            let sample = amplitude * sin(Double(index) * 2 * .pi * frequency / 48000)
            meter.add(left: sample, right: sample)
        }
    }

    private static func toneFile(to url: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 144_000))
        let channels = try #require(buffer.floatChannelData)
        buffer.frameLength = buffer.frameCapacity
        for index in 0 ..< Int(buffer.frameLength) {
            let level = (48000 ..< 96000).contains(index) ? 0.1 : 0.8
            let sample = Float(level * sin(Double(index) * 2 * .pi / 48))
            channels[0][index] = sample
            channels[1][index] = sample
        }
        try file.write(from: buffer)
    }
}
