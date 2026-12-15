import AVFoundation
import CryptoKit
import Foundation
@testable import ShotsMedia
import Testing

/// Files the app delivers must be fresh copies with no private generation data; files in the project never change.
@Suite("Delivered scene files are clean copies", .serialized)
struct SceneDeliveryCleanTests {
    private struct Fixture {
        let base: URL
        let project: URL
        let out: URL
        let cut: SceneCut
        let sources: [SceneCut.Source]
    }

    @Test(arguments: [SceneCodec.h264, SceneCodec.proRes])
    func everyDeliveredFileIsFreeOfPlantedDataAndOriginalsAreUntouched(codec: SceneCodec) async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let originals = try fixture.sources.map(\.url)
        // Control: the same scan and metadata reader must see the planted data, or a clean result means nothing.
        for url in originals {
            #expect(try Data(contentsOf: url).range(of: Data("SENTINEL-COMMENT-4d20".utf8)) != nil)
            #expect(try Data(contentsOf: url).range(of: Data("SENTINEL-WORKFLOW-c1e9".utf8)) != nil)
            let found = try await metadataText(of: url)
            #expect(found.contains { $0.contains("SENTINEL-COMMENT-4d20") })
            #expect(found.contains { $0.contains("SENTINEL-WORKFLOW-c1e9") })
        }
        let before = try hashes(under: fixture.project)

        for mode in SceneExportMode.allCases {
            _ = try await SceneExport.write(
                fixture.cut, mode: mode, codec: codec, gainDB: -3, allowGaps: false, to: fixture.out
            )
        }

        let delivered = try files(under: fixture.out)
        #expect(delivered.count == 1 + 3 + 3)
        for url in delivered {
            let bytes = try Data(contentsOf: url)
            for needle in ["SENTINEL-", fixture.project.path, fixture.base.path] {
                #expect(bytes.range(of: Data(needle.utf8)) == nil, "\(url.lastPathComponent) holds \(needle)")
            }
            if url.pathExtension != "fcpxml" {
                #expect(try await metadataText(of: url).allSatisfy { !$0.contains("SENTINEL-") })
            }
        }
        #expect(try hashes(under: fixture.project) == before)
    }

    @Test func editListUsesRelativeCopiesWithMatchingTimingTracksAndColour() async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let folder = try await SceneExport.write(
            fixture.cut, mode: .fcpxml, codec: .h264, gainDB: 0, allowGaps: false, to: fixture.out
        )
        let xml = try XMLDocument(contentsOf: folder.appendingPathComponent("Sentinel cut.fcpxml"))
        let assets = try xml.nodes(forXPath: "/fcpxml/resources/asset").compactMap { $0 as? XMLElement }
        #expect(assets.count == fixture.sources.count)
        #expect(try parse(#require(xml.nodes(forXPath: "//sequence/@duration").first?.stringValue)) ==
            fixture.cut.duration)
        for (asset, source) in zip(assets, fixture.sources) {
            let src = try #require(asset.elements(forName: "media-rep").first?.attribute(forName: "src")?.stringValue)
            #expect(!src.hasPrefix("/") && !src.contains("://") && !src.contains(".."))
            let copy = try folder.appendingPathComponent(#require(src.removingPercentEncoding))
            #expect(FileManager.default.fileExists(atPath: copy.path))
            #expect(copy.standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path + "/"))
            #expect(asset.attribute(forName: "name")?.stringValue?.contains(source.url.lastPathComponent) == false)

            let delivered = AVURLAsset(url: copy)
            let video = try #require(try await delivered.loadTracks(withMediaType: .video).first)
            let range = try await video.load(.timeRange)
            #expect(try parse(#require(asset.attribute(forName: "start")?.stringValue)) == range.start)
            #expect(try parse(#require(asset.attribute(forName: "duration")?.stringValue)) == range.duration)

            let original = AVURLAsset(url: source.url)
            let originalVideo = try #require(try await original.loadTracks(withMediaType: .video).first)
            #expect(try await frames(of: copy, in: nil) == frames(of: source.url, in: source.span))
            #expect(try await video.load(.nominalFrameRate) == originalVideo.load(.nominalFrameRate))
            #expect(try await delivered.loadTracks(withMediaType: .audio).count ==
                original.loadTracks(withMediaType: .audio).count)
            let tags = try await colour(of: video)
            let sourceTags = try await colour(of: originalVideo)
            #expect(sourceTags.allSatisfy { $0 != nil }, "An untagged fixture proves nothing.")
            #expect(tags == sourceTags, "\(tags) vs \(sourceTags)")
        }
    }

    // MARK: Fixture

    private func makeFixture() async throws -> Fixture {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("SceneDeliveryClean-\(UUID())")
        let project = base.appendingPathComponent("SENTINEL-PATH/project", isDirectory: true)
        let outputs = project.appendingPathComponent("takes/one/outputs", isDirectory: true)
        let out = base.appendingPathComponent("export", isDirectory: true)
        let scratch = base.appendingPathComponent("scratch", isDirectory: true)
        for folder in [outputs, out, scratch] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("{\"prompt\": \"SENTINEL-PROMPT-7f3a\"}".utf8).write(to: project.appendingPathComponent("take.json"))
        var sources: [SceneCut.Source] = []
        for (index, audible) in [true, false].enumerated() {
            let made = try await SceneMovieFixture.source(
                first: 0, count: 9, in: scratch, audible: audible
            )
            let url = outputs.appendingPathComponent("take-\(index).mov")
            try await plantMetadata(in: made.url, to: url)
            sources.append(SceneCut.Source(
                url: url, span: made.span, size: made.size, frameDuration: made.frameDuration, hasAudio: audible
            ))
        }
        let cut = SceneCut(
            name: "Sentinel cut",
            size: SceneMovieFixture.size,
            frameDuration: SceneMovieFixture.cadence,
            placements: [
                SceneMovieFixture.placement("Door", source: sources[0], frames: 2 ..< 8),
                SceneMovieFixture.placement("Hall", source: sources[1], frames: 1 ..< 5),
                SceneMovieFixture.placement("Door again", source: sources[0], frames: 4 ..< 6),
            ]
        )
        try? FileManager.default.removeItem(at: scratch)
        return Fixture(base: base, project: project, out: out, cut: cut, sources: sources)
    }

    /// Rewrites a fixture as a bt709-tagged SDR movie, like ComfyUI's, with planted container metadata.
    private func plantMetadata(in source: URL, to destination: URL) async throws {
        func item(_ key: String, _ value: String) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = key as NSString
            item.value = value as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            return item
        }
        let asset = AVURLAsset(url: source)
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(url: destination, fileType: .mov)
        writer.metadata = [
            item("com.example.comment", "SENTINEL-COMMENT-4d20"),
            item("com.example.workflow", "SENTINEL-WORKFLOW-c1e9"),
        ]
        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = []
        let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let size = try await video.load(.naturalSize)
        let pictures = AVAssetReaderTrackOutput(track: video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        pairs.append((pictures, AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ])))
        if let audio = try await asset.loadTracks(withMediaType: .audio).first {
            pairs.append((
                AVAssetReaderTrackOutput(track: audio, outputSettings: nil),
                AVAssetWriterInput(mediaType: .audio, outputSettings: nil)
            ))
        }
        for (output, input) in pairs {
            reader.add(output)
            writer.add(input)
        }
        #expect(reader.startReading() && writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for (output, input) in pairs {
            while let sample = output.copyNextSampleBuffer() {
                while !input.isReadyForMoreMediaData {
                    try await Task.sleep(for: .milliseconds(2))
                }
                #expect(input.append(sample))
            }
            input.markAsFinished()
        }
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }

    // MARK: Inspection

    private func files(under root: URL) throws -> [URL] {
        let keys: [URLResourceKey] = [.isRegularFileKey]
        let walker = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys))
        return try walker.compactMap { $0 as? URL }
            .filter { try $0.resourceValues(forKeys: Set(keys)).isRegularFile == true }
            .sorted { $0.path < $1.path }
    }

    private func hashes(under root: URL) throws -> [String: String] {
        try Dictionary(uniqueKeysWithValues: files(under: root).map { url in
            try (
                String(url.path.dropFirst(root.path.count)),
                SHA256.hash(data: Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
            )
        })
    }

    private func metadataText(of url: URL) async throws -> [String] {
        let asset = AVURLAsset(url: url)
        var items = try await asset.load(.metadata)
        for format in try await asset.load(.availableMetadataFormats) {
            try await items += asset.loadMetadata(for: format)
        }
        var text: [String] = []
        for item in items {
            try await text.append(item.load(.stringValue) ?? "")
            text.append(String(describing: item.key ?? "" as NSString))
        }
        return text
    }

    private func frames(of url: URL, in span: CMTimeRange?) async throws -> Int {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        if let span { reader.timeRange = span }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        #expect(reader.startReading())
        var count = 0
        while output.copyNextSampleBuffer() != nil {
            count += 1
        }
        return count
    }

    private func colour(of track: AVAssetTrack) async throws -> [String?] {
        let descriptions = try await track.load(.formatDescriptions)
        let format = try #require(descriptions.first)
        return [
            kCMFormatDescriptionExtension_ColorPrimaries, kCMFormatDescriptionExtension_TransferFunction,
            kCMFormatDescriptionExtension_YCbCrMatrix,
        ].map { CMFormatDescriptionGetExtension(format, extensionKey: $0) as? String }
    }

    /// FCPXML rational seconds: `3/8s` or `2s`.
    private func parse(_ text: String) throws -> CMTime {
        let parts = text.dropLast().split(separator: "/").compactMap { Int64($0) }
        return CMTime(value: parts[0], timescale: parts.count > 1 ? CMTimeScale(parts[1]) : 1)
    }
}
