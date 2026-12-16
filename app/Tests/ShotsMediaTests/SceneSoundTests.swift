import AVFoundation
@testable import ShotsMedia
import Testing

/// H3 makes its sound at 32 kHz and imports are often 44.1 kHz. Films are exported at 48 kHz.
@Suite("Scene sound at other rates")
struct SceneSoundTests {
    private static let pitch = 2 * Double.pi * 440
    private static let frames = 9

    /// Nine numbered frames starting one second into the file, with a steady tone underneath.
    private func movie(rate: Double, compressed: Bool = false, in folder: URL) async throws -> SceneCut.Source {
        let sound = folder.appendingPathComponent(UUID().uuidString + (compressed ? ".m4a" : ".caf"))
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        // Copying AAC into a movie counts its padding as sound, so a compressed take needs a little more to start with.
        let count = Int((Double(Self.frames) / 24 * rate).rounded()) * (compressed ? 2 : 1)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        for index in 0 ..< count {
            let value = Float(0.5 * sin(Self.pitch * Double(index) / rate))
            buffer.floatChannelData?[0][index] = value
            buffer.floatChannelData?[1][index] = -value
        }
        do {
            let file = try AVAudioFile(forWriting: sound, settings: compressed ? [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000,
            ] : [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            ])
            try file.write(from: buffer)
        }
        let picture = try await SceneMovieFixture.source(first: 0, count: Self.frames, in: folder, audible: false)
        let composition = AVMutableComposition()
        let start = SceneMovieFixture.time(24)
        for (url, type) in try [(#require(picture.url), AVMediaType.video), (sound, .audio)] {
            let asset = AVURLAsset(url: url)
            let source = try #require(try await asset.loadTracks(withMediaType: type).first)
            let track = try #require(composition.addMutableTrack(
                withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid
            ))
            let range = try await source.load(.timeRange)
            let length = SceneMovieFixture.time(Self.frames + (compressed && type == .audio ? 2 : 0))
            try track.insertTimeRange(CMTimeRange(start: range.start, duration: length), of: source, at: start)
        }
        let session = try #require(AVAssetExportSession(
            asset: composition, presetName: AVAssetExportPresetPassthrough
        ))
        let url = folder.appendingPathComponent("\(UUID()).mov")
        try await session.export(to: url, as: .mov)
        return SceneCut.Source(
            url: url, span: CMTimeRange(start: start, duration: SceneMovieFixture.time(Self.frames)),
            size: picture.size, frameDuration: picture.frameDuration, hasAudio: true
        )
    }

    private func cut(_ source: SceneCut.Source, _ parts: [Range<Int>]) -> SceneCut {
        SceneCut(
            name: "Tone", size: SceneMovieFixture.size, frameDuration: SceneMovieFixture.cadence,
            placements: parts.map { SceneMovieFixture.placement("Tone", source: source, frames: $0) }
        )
    }

    /// The left channel of the finished film. 48 kHz is read without conversion.
    private func left(_ cut: SceneCut, in folder: URL) async throws -> [Float] {
        let url = folder.appendingPathComponent("\(UUID()).mov")
        try await SceneMovie.write(cut, codec: .proRes, gainDB: 0, to: url)
        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.sampleRate == 48000)
        let buffer = try #require(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)
        ))
        try file.read(into: buffer)
        let channel = try #require(buffer.floatChannelData?[0])
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    @Test(arguments: [24000.0, 32000, 44100, 48000])
    func everySampleIsWhereTheSourcePutIt(rate: Double) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try await movie(rate: rate, in: folder)
        func furthest(_ samples: [Float], from frame: Int) -> Double {
            // The tone starts and stops dead, so the very ends of the take ring a little at any rate.
            samples.enumerated().dropFirst(64).dropLast(64).map { index, value in
                abs(Double(value) - 0.5 * sin(Self.pitch * (Double(index) / 48000 + Double(frame) / 24)))
            }.max() ?? 1
        }
        let whole = try await left(cut(source, [0 ..< 9]), in: folder)
        #expect(whole.count == 18000)
        #expect(furthest(whole, from: 0) < 0.002)
        #expect(whole.suffix(64).contains { abs($0) > 0.1 })
        let trimmed = try await left(cut(source, [3 ..< 8]), in: folder)
        #expect(trimmed.count == 10000)
        #expect(furthest(trimmed, from: 3) < 0.002)
        // Two parts that meet in the source play as one.
        #expect(try await left(cut(source, [0 ..< 4, 4 ..< 9]), in: folder) == whole)
    }

    /// Delivered H3 takes are 32 kHz AAC, which starts with padding that must not be heard or counted.
    @Test func compressedSoundKeepsItsPlaceAndLength() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try await movie(rate: 32000, compressed: true, in: folder)
        let film = try await left(cut(source, [2 ..< 5, 5 ..< 8, 1 ..< 4]), in: folder)
        #expect(film.count == 18000)
        for (index, value) in film.enumerated() where index % 6000 > 64 && index % 6000 < 5936 {
            let start = [2, 5, 1][index / 6000]
            let wanted = 0.5 * sin(Self.pitch * (Double(index % 6000) / 48000 + Double(start) / 24))
            try #require(abs(Double(value) - wanted) < 0.03, "sample \(index)")
        }
    }

    /// Reading at another rate used to lose a different piece from one export to the next.
    @Test func manyExportsAtOnceAllSoundTheSame() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cut = try await cut(movie(rate: 32000, in: folder), [0 ..< 9])
        let films = try await withThrowingTaskGroup(of: [Float].self) { group in
            for _ in 0 ..< 12 {
                group.addTask { try await left(cut, in: folder) }
            }
            return try await group.reduce(into: Set<[Float]>()) { $0.insert($1) }
        }
        #expect(films.count == 1)
    }
}
