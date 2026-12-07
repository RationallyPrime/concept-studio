import AVFoundation
@testable import ShotsMedia
import Testing

/// Add a generated tone to the existing four-bit, frame-labelled H.264 movies without recompressing them.
/// Each frame's number also controls its amplitude, so decoded picture and sound can be compared at cuts.
enum SceneMovieFixture {
    static let size = CGSize(width: 128, height: 96)
    static let cadence = CMTime(value: 1, timescale: 24)
    static let samplesPerFrame = 2000

    static func time(_ frames: Int) -> CMTime {
        CMTime(value: CMTimeValue(frames), timescale: 24)
    }

    static func cut(in folder: URL) async throws -> SceneCut {
        let a = try await source(first: 0, count: 9, in: folder, audible: true)
        let b = try await source(first: 8, count: 4, in: folder, audible: true, startFrame: 24)
        let silent = try await source(first: 0, count: 9, in: folder, audible: false)
        return SceneCut(name: "Frame check", size: size, frameDuration: cadence, placements: [
            placement("B", source: b, frames: 1 ..< 3), placement("A", source: a, frames: 1 ..< 8),
            placement("B", source: b, frames: 1 ..< 3), placement("Silent", source: silent, frames: 3 ..< 4),
        ])
    }

    static func placement(_ name: String, source: SceneCut.Source?, frames: Range<Int>) -> SceneCut.Placement {
        .init(
            id: UUID(),
            name: name,
            source: source,
            range: CMTimeRange(
                start: (source?.span.start ?? .zero) + time(frames.lowerBound),
                duration: time(frames.count)
            ),
            frameCount: source.map { Int(($0.span.duration.seconds * 24).rounded()) } ?? frames.count,
            inFrame: frames.lowerBound,
            outFrameExclusive: frames.upperBound
        )
    }

    static func source(
        first: Int,
        count: Int,
        in folder: URL,
        audible: Bool,
        rotation: CGAffineTransform = .identity,
        startFrame: Int = 0
    ) async throws -> SceneCut.Source {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Production/numbered-\(first)-\(count).mov")
        let span = CMTimeRange(start: .zero, duration: time(count))
        var url = fixture
        if audible || startFrame != 0 || rotation != .identity {
            let soundURL = folder.appendingPathComponent("\(UUID()).caf")
            let video = AVURLAsset(url: fixture)
            let visual = try #require(try await video.loadTracks(withMediaType: .video).first)
            let composition = AVMutableComposition()
            let pic = try #require(composition.addMutableTrack(
                withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ))
            try pic.insertTimeRange(span, of: visual, at: time(startFrame))
            pic.preferredTransform = rotation
            if audible {
                try writeAudio(first: first, count: count, to: soundURL)
                let audio = AVURLAsset(url: soundURL)
                let sound = try #require(try await audio.loadTracks(withMediaType: .audio).first)
                let mix = try #require(composition.addMutableTrack(
                    withMediaType: .audio,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                ))
                try mix.insertTimeRange(span, of: sound, at: time(startFrame))
            }
            let session = try #require(AVAssetExportSession(
                asset: composition,
                presetName: AVAssetExportPresetPassthrough
            ))
            url = folder.appendingPathComponent("\(UUID()).mov")
            try await session.export(to: url, as: .mov)
        }
        return SceneCut.Source(
            url: url,
            span: CMTimeRange(start: time(startFrame), duration: span.duration),
            size: CGSize(width: 64, height: 32),
            frameDuration: cadence,
            hasAudio: audible
        )
    }

    static func amplitude(for label: Int) -> Double {
        Double(label + 1) * 0.024
    }

    private static func writeAudio(first: Int, count: Int, to url: URL) throws {
        let frames = count * samplesPerFrame
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = buffer.frameCapacity
        let channels = try #require(buffer.floatChannelData)
        for index in 0 ..< frames {
            let tone = sin(2 * Double.pi * Double(index) / 48)
            let amplitude = amplitude(for: first + index / samplesPerFrame)
            channels[0][index] = Float(tone * amplitude)
            channels[1][index] = Float(tone * amplitude)
        }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        try AVAudioFile(forWriting: url, settings: settings).write(from: buffer)
    }
}
