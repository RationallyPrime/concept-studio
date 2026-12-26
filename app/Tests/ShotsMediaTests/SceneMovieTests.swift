import AVFoundation
@testable import ShotsMedia
import Testing

@Suite("Scene playback and movie exports", .serialized)
struct SceneMovieTests {
    @Test(arguments: SceneCodec.allCases)
    func moviesContainFrameLabelsAndSynchronousSound(codec: SceneCodec) async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cut = try await SceneMovieFixture.cut(in: folder)
        let gain = 6.0
        let url = try await SceneExport.write(
            cut,
            mode: .movie,
            codec: codec,
            gainDB: gain,
            allowGaps: false,
            to: folder
        )
        try await check(
            url,
            codec: codec,
            labels: [9, 10, 1, 2, 3, 4, 5, 6, 7, 9, 10, 3],
            audioLabels: [9, 10, 1, 2, 3, 4, 5, 6, 7, 9, 10, nil],
            gain: gain
        )
    }

    @Test func separatePlacementsReassembleWithSceneGainAndOriginalSilence() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cut = try await SceneMovieFixture.cut(in: folder)
        let clips = try await SceneExport.write(
            cut,
            mode: .clips,
            codec: .proRes,
            gainDB: -3,
            allowGaps: false,
            to: folder
        )
        let urls = try FileManager.default.contentsOfDirectory(at: clips, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        #expect(urls.map(\.lastPathComponent) == ["01 - B.mov", "02 - A.mov", "03 - B.mov", "04 - Silent.mov"])
        let labels = [[9, 10], Array(1 ... 7), [9, 10], [3]]
        var duration = CMTime.zero
        for (index, url) in urls.enumerated() {
            try await check(
                url,
                codec: .proRes,
                labels: labels[index],
                audioLabels: index == 3 ? [nil] : labels[index].map { Optional($0) },
                gain: -3
            )
            duration = try await duration + AVURLAsset(url: url).load(.duration)
        }
        #expect(duration == cut.duration)
    }

    @Test @MainActor func viewerPresentsTheTrimmedSourcePicturesAtEachEditFrame() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cut = try await SceneMovieFixture.cut(in: folder)
        let item = try await SceneMovie.playerItem(cut)
        let a = try await compressedFrames(AVURLAsset(url: #require(cut.placements[1].url)))
        let b = try await compressedFrames(AVURLAsset(url: #require(cut.placements[0].url)))
        #expect(b.map(\.time) == (24 ..< 28).map { SceneMovieFixture.time($0) })
        let actual = try await compressedFrames(item.asset)
        #expect(actual.map(\.time) == (0 ..< 12).map { SceneMovieFixture.time($0) })
        let expected = Array(b[1 ..< 3]) + Array(a[1 ..< 8]) + Array(b[1 ..< 3]) + [a[3]]
        #expect(actual.map(\.bytes) == expected.map(\.bytes))
    }

    private func compressedFrames(_ asset: AVAsset) async throws -> [(time: CMTime, bytes: Data)] {
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        try #require(reader.startReading())
        var frames: [(CMTime, Data)] = []
        while let sample = output.copyNextSampleBuffer() {
            guard sample.numSamples > 0, let block = sample.dataBuffer else { continue }
            var bytes = Data(count: block.dataLength)
            try bytes.withUnsafeMutableBytes { pointer in
                let address = try #require(pointer.baseAddress)
                let status = CMBlockBufferCopyDataBytes(
                    block,
                    atOffset: 0,
                    dataLength: pointer.count,
                    destination: address
                )
                try #require(status == noErr)
            }
            frames.append((sample.outputPresentationTimeStamp, bytes))
        }
        try #require(reader.status == .completed)
        return frames
    }

    @Test func eachPlacementsOwnGainAddsToTheMoviesWithoutChangingSourceBytes() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = try await SceneMovieFixture.cut(in: folder)
        let cut = SceneCut(
            name: fixture.name, size: fixture.size, frameDuration: fixture.frameDuration,
            placements: zip(fixture.placements, [6.0, -6, 0, 0]).map { item, gain in
                var item = item
                item.gainDB = gain
                return item
            }
        )
        let levels = SceneLevels(cut, gainDB: 3)
        let sources = Set(cut.placements.compactMap(\.url))
        let original = try sources.map { try Data(contentsOf: $0) }
        let movie = try await SceneMovie.composition(cut)
        let audio = try #require(try await movie.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: movie)
        // The fixture's stored PCM is already stereo float32. Native reads need no audio converter.
        let output = AVAssetReaderTrackOutput(track: audio, outputSettings: nil)
        reader.add(output)
        try #require(reader.startReading())
        let labels = [9, 10, 1, 2, 3, 4, 5, 6, 7, 9, 10]
        var peaks = Array(repeating: Float(0), count: labels.count)
        while let sample = output.copyNextSampleBuffer() {
            guard sample.numSamples > 0 else { continue }
            try SceneMovie.scalePCM(sample, by: levels)
            let values = try ScenePCM.samples(sample)
            let start = Int(sample.outputPresentationTimeStamp.convertScale(48000, method: .roundHalfAwayFromZero)
                .value)
            for i in 0 ..< values.count / 2 {
                let frame = (start + i) / SceneMovieFixture.samplesPerFrame
                if peaks.indices.contains(frame) { peaks[frame] = max(peaks[frame], abs(values[2 * i])) }
            }
        }
        #expect(reader.status == .completed)
        let gains = [9.0, 9, -3, -3, -3, -3, -3, -3, -3, 3, 3]
        for ((peak, label), gain) in zip(zip(peaks, labels), gains) {
            #expect(
                abs(Double(peak) - pow(10, gain / 20) * SceneMovieFixture.amplitude(for: label)) < 0.0001,
                "\(label) at \(gain) dB peaks at \(peak)"
            )
        }
        // The meter hears the same levels the encoder writes.
        let loudness = try await SceneLoudness.measure(cut, target: .noChange)
        let loudest = pow(10, 6 / 20.0) * SceneMovieFixture.amplitude(for: 10)
        #expect(try abs(pow(10, #require(loudness.beforePeakDB) / 20) - loudest) < 0.001)
        #expect(try sources.map { try Data(contentsOf: $0) } == original)
    }

    @Test @MainActor func viewerKeepsStoryboardDurationAndCompositionSourceTrims() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let take = try await SceneMovieFixture.source(first: 8, count: 4, in: folder, audible: false)
        let missing = SceneMovieFixture.placement("Storyboard", source: nil, frames: 0 ..< 24)
        let clip = SceneMovieFixture.placement("Close", source: take, frames: 1 ..< 3)
        for placements in [[missing], [missing, clip, missing], [clip, clip]] {
            let cut = SceneCut(
                name: "Preview",
                size: SceneMovieFixture.size,
                frameDuration: SceneMovieFixture.cadence,
                placements: placements
            )
            let item = try await SceneMovie.playerItem(cut)
            #expect(try await item.asset.load(.duration) == cut.duration)
            let picture = try #require(item.videoComposition)
            #expect(picture.frameDuration == cut.frameDuration)
            #expect(picture.renderSize == cut.size)
            let track = try #require(try await item.asset.loadTracks(withMediaType: .video).first)
            let segments = try await track.load(.segments)
            for p in cut.placements where p.url != nil {
                let segment = try #require(segments.first { $0.timeMapping.target.start == p.offset })
                #expect(segment.timeMapping.source == p.range)
                #expect(segment.timeMapping.target.duration == p.range.duration)
            }
        }
    }

    @Test func offGridSourceFramesKeepBothVideoAndAudioAlignedInRepeatedAndIndividualClips() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try await SceneMovieFixture.source(first: 0, count: 9, in: folder, audible: true)
        let range = CMTimeRange(start: .zero, duration: CMTime(value: 42, timescale: 1000))
        let p = SceneCut.Placement(
            id: UUID(),
            name: "Off grid",
            source: source,
            range: range,
            frameCount: 9,
            inFrame: 0,
            outFrameExclusive: 1
        )
        for count in [1, 3] {
            let cut = SceneCut(
                name: "Cadence",
                size: source.size,
                frameDuration: SceneMovieFixture.cadence,
                placements: Array(repeating: p, count: count)
            )
            let asset = try await SceneMovie.composition(cut)
            #expect(try await asset.load(.duration) == SceneMovieFixture.time(count))
            for type in [AVMediaType.video, .audio] {
                let track = try #require(try await asset.loadTracks(withMediaType: type).first)
                let segments = try await track.load(.segments)
                #expect(segments.map(\.timeMapping.source) == Array(repeating: range, count: count))
                #expect(segments.map(\.timeMapping.target.start) == (0 ..< count).map { SceneMovieFixture.time($0) })
                #expect(segments.allSatisfy { $0.timeMapping.target.duration == SceneMovieFixture.cadence })
            }
        }
    }

    @Test @MainActor func fitsTheOrientedFrameInsideTheEditCanvas() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let src = try await SceneMovieFixture.source(
            first: 8,
            count: 4,
            in: folder,
            audible: true,
            rotation: CGAffineTransform(rotationAngle: .pi / 2)
        )
        let cut = SceneCut(
            name: "Portrait",
            size: SceneMovieFixture.size,
            frameDuration: SceneMovieFixture.cadence,
            placements: [SceneMovieFixture.placement("Turn", source: src, frames: 0 ..< 4)]
        )
        let item = try await SceneMovie.playerItem(cut)
        let instruction = try #require(item.videoComposition?.instructions.first as? AVVideoCompositionInstruction)
        let layer = try #require(instruction.layerInstructions.first)
        var transform = CGAffineTransform.identity
        #expect(layer.getTransformRamp(for: .zero, start: &transform, end: nil, timeRange: nil))
        let rect = CGRect(origin: .zero, size: src.size).applying(transform)
        #expect(abs(rect.width - 48) < 0.01 && abs(rect.height - 96) < 0.01)
        #expect(abs(rect.midX - cut.size.width / 2) < 0.01 && abs(rect.midY - cut.size.height / 2) < 0.01)
    }

    /// The numbered picture is white along one side. Both crops leave some of it just outside the scene's frame.
    @Test(arguments: [
        (0.0, SceneCrop(x: 0.625, y: 0, width: 0.25, height: 1)),
        (Double.pi / 2, SceneCrop(x: 0.25, y: 0.5, width: 0.5, height: 0.5)),
    ])
    @MainActor func aFilmShowsACroppedShotAsItsOwnSceneFramedIt(turn: Double, crop: SceneCrop) async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try await SceneMovieFixture.source(
            first: 8,
            count: 4,
            in: folder,
            audible: true,
            rotation: CGAffineTransform(rotationAngle: turn)
        )
        var item = SceneMovieFixture.placement("Close", source: source, frames: 0 ..< 4)
        item.crop = crop
        let scene = CGSize(width: 48, height: 96), film = CGSize(width: 144, height: 96)
        let alone = try await picture(item, canvas: scene)
        item.frame = scene
        let shown = try await picture(item, canvas: film)
        #expect(alone.contains { $0 > 100 })
        for y in 0 ..< 96 {
            // One pixel on each side of the frame's edge may be blended.
            for x in 0 ..< 144 where abs(x - 48) > 1 && abs(x - 96) > 1 {
                let expected = (48 ..< 96).contains(x) ? Int(alone[y * 48 + x - 48]) : 0
                #expect(abs(Int(shown[y * 144 + x]) - expected) <= 12, "\(x), \(y)")
            }
        }
    }

    /// The first frame's grey levels, row by row.
    @MainActor private func picture(_ item: SceneCut.Placement, canvas: CGSize) async throws -> [UInt8] {
        let movie = try await SceneMovie.playerItem(SceneCut(
            name: "Frame", size: canvas, frameDuration: SceneMovieFixture.cadence, placements: [item]
        ))
        let generator = AVAssetImageGenerator(asset: movie.asset)
        generator.videoComposition = movie.videoComposition
        let image = try await generator.image(at: .zero).image
        let width = Int(canvas.width), height = Int(canvas.height)
        #expect(image.width == width && image.height == height)
        var pixels = [UInt8](repeating: 0, count: width * height)
        let context = try #require(CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.draw(image, in: CGRect(origin: .zero, size: canvas))
        return pixels
    }

    @Test func cancelAfterFirstEncodedFrameRemovesPartialMovie() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cut = try await SceneMovieFixture.cut(in: folder)
        let url = folder.appendingPathComponent("cancel.mov")
        let encode = Task {
            try await SceneMovie.write(cut, codec: .proRes, gainDB: 0, to: url) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { try await encode.value }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    private func check(_ url: URL, codec: SceneCodec, labels: [Int], audioLabels: [Int?], gain: Double) async throws {
        let facts = try await VideoInspector.facts(url)
        #expect(facts.codec == (codec == .h264 ? "avc1" : "apcn"))
        #expect(facts.presentationTimes == labels.indices.map { SceneMovieFixture.time($0) })
        #expect(facts.width == 128 && facts.height == 96)
        let movie = AVURLAsset(url: url)
        #expect(try await movie.load(.duration) == SceneMovieFixture.time(labels.count))
        let video = try #require(try await movie.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: movie)
        let output = AVAssetReaderTrackOutput(track: video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(output)
        try #require(reader.startReading())
        var decoded: [Int] = []
        while let sample = output.copyNextSampleBuffer(), let pixels = sample.imageBuffer {
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(pixels)?.assumingMemoryBound(to: UInt8.self))
            let stride = CVPixelBufferGetBytesPerRow(pixels)
            let row = base.advanced(by: 48 * stride)
            decoded.append((0 ..< 4).reduce(0) { $0 + (row[(16 + 32 * $1) * 4] > 127 ? 1 << $1 : 0) })
            #expect(base[64 * 4] < 32, "The extra height must letterbox the whole source.")
        }
        #expect(reader.status == .completed)
        #expect(decoded == labels)
        try await checkAudio(movie, labels: audioLabels, gain: gain)
    }

    private func checkAudio(_ movie: AVURLAsset, labels: [Int?], gain: Double) async throws {
        let tracks = try await movie.loadTracks(withMediaType: .audio)
        guard labels.contains(where: { $0 != nil }) else {
            #expect(tracks.isEmpty)
            return
        }
        let track = try #require(tracks.first)
        let reader = try AVAssetReader(asset: movie)
        let pcm = AVAssetReaderTrackOutput(track: track, outputSettings: ScenePCM.readSettings)
        reader.add(pcm)
        try #require(reader.startReading())
        var peaks = Array(repeating: Float(0), count: labels.count)
        while let sample = pcm.copyNextSampleBuffer() {
            let values = try ScenePCM.samples(sample)
            let start = Int(sample.outputPresentationTimeStamp.convertScale(48000, method: .roundHalfAwayFromZero)
                .value)
            for i in 0 ..< values.count / 2 {
                let index = start + i
                guard index >= 0,
                      (400 ..< 1600).contains(index % SceneMovieFixture.samplesPerFrame),
                      peaks.indices.contains(index / SceneMovieFixture.samplesPerFrame) else { continue }
                let frame = index / SceneMovieFixture.samplesPerFrame
                peaks[frame] = max(peaks[frame], abs(values[2 * i]))
            }
        }
        #expect(reader.status == .completed)
        for (peak, label) in zip(peaks, labels) {
            let expected = label.map { SceneMovieFixture.amplitude(for: $0) * pow(10, gain / 20) } ?? 0
            #expect(abs(Double(peak) - expected) < max(0.006, 0.08 * expected))
        }
    }
}
