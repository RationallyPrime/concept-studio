import AudioToolbox
import AVFoundation
import PrevisCore
@testable import ShotsMedia
import Testing

/// Sandboxed hosts can read PCM while Core Audio exposes no AAC encoder for M4A.
let scratchAACAvailable: Bool = {
    var encoder = AudioComponentDescription(
        componentType: kAudioEncoderComponentType, componentSubType: kAudioFormatMPEG4AAC,
        componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0
    )
    return AudioComponentFindNext(nil, &encoder) != nil
}()

@MainActor
struct ScratchAudioTests {
    @Test func playbackSeeksIntoActiveRecordingsAndSchedulesFutureLinesBeforeTheCut() throws {
        var shot = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first?.shots.first)
        let recording = ScratchRecording(fileName: "scratch_000000000001.wav", duration: FrameGrid.time(ofFrame: 4))
        shot.scratchAudio = recording
        shot.dialogue = [Int.min, 1, 5, 6].map {
            DialogueLine(id: "line-\($0)", startFrame: $0, text: "", recording: recording)
        }
        let cues = ScratchPlayback.cues(for: shot, at: 3, endFrame: 6)
        #expect(cues.map(\.offset) == [FrameGrid.time(ofFrame: 3), FrameGrid.time(ofFrame: 2), 0])
        #expect(cues.map(\.delay) == [0, 0, FrameGrid.time(ofFrame: 2)])
        let resumed = ScratchPlayback.cues(for: shot, at: 5, endFrame: 6)
        #expect(resumed.count == 1)
        #expect(resumed.first?.offset == 0)
        #expect(ScratchPlayback.cues(for: shot, at: 6, endFrame: 6).isEmpty)
    }

    private func cuts(in folder: URL) async throws -> [(Shot, Int, Int)] {
        let recording = try await Self.tone(in: folder)
        var first = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first?.shots.first)
        var second = first
        first.scratchAudio = recording
        first.dialogue = [DialogueLine(id: "overlap", startFrame: 2, text: "Wait.", recording: recording)]
        second.dialogue = [DialogueLine(id: "reply", startFrame: 2, text: "Here.", recording: recording)]
        return [(first, 0, 4), (second, 4, 9)]
    }

    @Test func mixPlacesOverlappingRecordingsAndTrimsTheirSourceRangesAtCuts() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let edits = try await cuts(in: folder)
        let result = try await ScratchAudioMix.composition(shots: edits, sourceDirectory: folder)
        let (composition, tracks) = try #require(result)
        #expect(try await composition.load(.duration) == SceneMovieFixture.time(9))
        #expect(tracks.count == 3)
        for (track, frames) in zip(tracks, [0 ..< 4, 2 ..< 4, 6 ..< 9]) {
            let segments = try await track.load(.segments).filter { !$0.isEmpty }
            let segment = try #require(segments.first?.timeMapping)
            #expect(segments.count == 1)
            #expect(segment.source.start == .zero)
            #expect(segment.source.duration == SceneMovieFixture.time(frames.count))
            #expect(segment.target.start == SceneMovieFixture.time(frames.lowerBound))
            #expect(segment.target.duration == segment.source.duration)
        }
    }

    @Test(.enabled(if: scratchAACAvailable)) func encodedMoviePreservesOverlapsSilenceAndPictureTiming() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let edits = try await cuts(in: folder)
        // A real nine-frame H.264 source lets us exercise the same muxer without a renderer.
        let source = try await SceneMovieFixture.source(first: 0, count: 9, in: folder, audible: false)
        let url = folder.appendingPathComponent("animatic.mp4")
        let wrote = try await ScratchAudioMix.attach(shots: edits, sourceDirectory: folder, to: source.url, output: url)
        #expect(wrote)
        let facts = try await VideoInspector.facts(url)
        let original = try await VideoInspector.facts(source.url)
        #expect(facts == original)
        let asset = AVURLAsset(url: url)
        #expect(try await asset.load(.duration) == SceneMovieFixture.time(9))
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let solo = try Self.peak(in: file, frame: 1)
        #expect(solo > 0.1)
        #expect(try Self.peak(in: file, frame: 3) > solo * 1.6)
        #expect(try Self.peak(in: file, frame: 5) < 0.02)
        #expect(try Self.peak(in: file, frame: 8) > 0.1)
    }

    @Test func clipsOutsideTheEditNeedNoMediaAndLeaveTheMovieSilent() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var shot = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first?.shots.first)
        shot.dialogue = [DialogueLine(
            id: "late", startFrame: 6, text: "Unheard.",
            recording: ScratchRecording(fileName: "scratch_000000000001.wav", duration: 1)
        )]
        let video = folder.appendingPathComponent("silent.mp4")
        let output = folder.appendingPathComponent("muxed.mp4")
        let wrote = try await ScratchAudioMix.attach(
            shots: [(shot, 0, 6)],
            sourceDirectory: nil,
            to: video,
            output: output
        )
        #expect(!wrote)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test(.enabled(
        if: renderingEnabled &&
            scratchAACAvailable
    )) func publishedAnimaticIncludesTheScratchTrack() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.shots[0].editFrameCount = 6
        scene.shots[0].scratchAudio = try await Self.tone(in: folder)
        let exporter = try AnimaticExporter(catalog: ContentCatalog.bundled())
        let output = try await exporter.export(scene: scene, burnIn: false, to: folder, audioDirectory: folder) { _ in }
        let url = output.appendingPathComponent("animatic.mp4")
        #expect(try await VideoInspector.facts(url).frameCount == 6)
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        #expect(try Self.peak(in: file, frame: 3) > 0.1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.path).sorted() == [
            "animatic.mp4",
            "cut-list.json",
        ])
    }

    static func tone(in directory: URL, frames: Int = 9) async throws -> ScratchRecording {
        let name = "scratch_000000000001.wav"
        let url = directory.appendingPathComponent(name)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let sampleCount = frames * SceneMovieFixture.samplesPerFrame
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount)))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData?[0])
        for index in 0 ..< sampleCount {
            samples[index] = 0.25 * sin(Float(index) * 2 * .pi / 40)
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        let waveform = try await ScratchAudio.waveform(at: url)
        #expect(waveform.peaks.count == 96)
        #expect(waveform.peaks.max() ?? 0 > 0.24)
        #expect(waveform.duration == FrameGrid.time(ofFrame: frames))
        return ScratchRecording(fileName: name, duration: waveform.duration, peaks: waveform.peaks)
    }

    /// Sample inside a frame to stay clear of AAC's rounding at the cut.
    private static func peak(in file: AVAudioFile, frame: Int) throws -> Float {
        let format = file.processingFormat
        file.framePosition = AVAudioFramePosition((Double(frame) + 0.4) / Double(FrameGrid.fps) * format.sampleRate)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        try file.read(into: buffer)
        let samples = try #require(buffer.floatChannelData?[0])
        return UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)).map { abs($0) }.max() ?? 0
    }
}
