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
        /// The same cut plus one gap whose issue text names a take and an output file, as the app's does.
        let gapCut: SceneCut
        let sources: [SceneCut.Source]
    }

    @Test(arguments: [SceneCodec.h264, SceneCodec.proRes])
    func everyDeliveredFileIsFreeOfPlantedDataAndOriginalsAreUntouched(codec: SceneCodec) async throws {
        let fixture = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let originals = try fixture.sources.map(\.url)
        // Control: the same scan and metadata reader must see each planted item in every form it was planted in,
        // or a clean result means nothing.
        for url in originals {
            let bytes = try Data(contentsOf: url)
            let found = try await metadataText(of: url)
            for (needle, encodings) in Self.planted {
                for encoding in encodings {
                    let form = try #require(needle.data(using: encoding))
                    #expect(bytes.range(of: form) != nil, "\(needle) \(encoding)")
                }
                #expect(found.contains { $0.contains(needle) }, "\(needle) not read back as metadata")
            }
        }
        let before = try hashes(under: fixture.project)

        for mode in SceneExportMode.allCases {
            // Only the edit list can carry a gap.
            _ = try await SceneExport.write(
                mode == .fcpxml ? fixture.gapCut : fixture.cut,
                mode: mode, codec: codec, gainDB: -3, allowGaps: mode == .fcpxml, to: fixture.out
            )
        }

        let delivered = try files(under: fixture.out)
        #expect(delivered.count == 1 + 3 + 3)
        for url in delivered {
            let bytes = try Data(contentsOf: url)
            for needle in Self.needles + [fixture.project.path, fixture.base.path] {
                for encoding in Self.encodings {
                    let form = try #require(needle.data(using: encoding))
                    #expect(bytes.range(of: form) == nil, "\(url.lastPathComponent) holds \(needle) as \(encoding)")
                }
            }
            if url.pathExtension != "fcpxml" {
                #expect(try await metadataText(of: url).allSatisfy { !$0.contains("SENTINEL-") })
            }
        }
        #expect(try hashes(under: fixture.project) == before)
        // Control for the gap: it is in the delivered XML, under a generic name.
        let xml = try XMLDocument(contentsOf: #require(delivered.first { $0.pathExtension == "fcpxml" }))
        #expect(try xml.nodes(forXPath: "//gap/@name").map(\.stringValue) == ["Lost door — missing media"])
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
        // One source's span starts at 1 s: its clips must start inside the zero-based copy, on the same source frame.
        #expect(fixture.sources.contains { $0.span.start != .zero })
        let clips = try xml.nodes(forXPath: "//asset-clip").compactMap { $0 as? XMLElement }
        for (clip, placement) in zip(clips, fixture.cut.placements) {
            let source = try #require(placement.source)
            let start = try parse(#require(clip.attribute(forName: "start")?.stringValue))
            #expect(start >= .zero)
            #expect(start + placement.range.duration <= source.span.duration)
            #expect(start + source.span.start == placement.range.start)
        }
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

    private static let encodings: [String.Encoding] = [.utf8, .utf16LittleEndian, .utf16BigEndian]
    private static let needles = ["SENTINEL-", "SENTINEL-TAKE-9b2e", "SENTINEL-OUTPUT-5a7d.mp4"]
    /// Each planted value and the byte encodings it must be findable in.
    private static let planted: [(String, [String.Encoding])] = [
        ("SENTINEL-COMMENT-4d20", [.utf8]),
        ("SENTINEL-WORKFLOW-c1e9", [.utf8]),
        ("SENTINEL-WIDE-ÜMLAUT-3b8f", [.utf16BigEndian]),
        ("SENTINEL-TRACK-77c1", [.utf8]),
    ]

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
            // The second source's span starts at 1 s, so the delivered copy's time shift is exercised end to end.
            let made = try await SceneMovieFixture.source(
                first: 0, count: 9, in: scratch, audible: audible
            )
            let url = outputs.appendingPathComponent("take-\(index).mov")
            let shift = SceneMovieFixture.time(audible ? 0 : 24)
            try await plantMetadata(in: made.url, to: url, shifting: shift)
            sources.append(SceneCut.Source(
                url: url, span: CMTimeRange(start: shift, duration: made.span.duration),
                size: made.size, frameDuration: made.frameDuration, hasAudio: audible
            ))
        }
        let placements = [
            SceneMovieFixture.placement("Door", source: sources[0], frames: 2 ..< 8),
            SceneMovieFixture.placement("Hall", source: sources[1], frames: 1 ..< 5),
            SceneMovieFixture.placement("Door again", source: sources[0], frames: 4 ..< 6),
        ]
        let gap = SceneCut.Placement(
            id: UUID(),
            name: "Lost door",
            source: nil,
            range: CMTimeRange(start: .zero, duration: SceneMovieFixture.time(3)),
            issue: "Take SENTINEL-TAKE-9b2e · SENTINEL-OUTPUT-5a7d.mp4 · Restore it at \(project.path)",
            frameCount: 3,
            inFrame: 0,
            outFrameExclusive: 3
        )
        func cut(_ placements: [SceneCut.Placement]) -> SceneCut {
            SceneCut(
                name: "Sentinel cut",
                size: SceneMovieFixture.size,
                frameDuration: SceneMovieFixture.cadence,
                placements: placements
            )
        }
        try? FileManager.default.removeItem(at: scratch)
        return Fixture(
            base: base, project: project, out: out,
            cut: cut(placements), gapCut: cut(placements + [gap]), sources: sources
        )
    }

    /// Rewrites a fixture as a bt709-tagged SDR movie, like ComfyUI's, with planted container metadata.
    private func plantMetadata(in source: URL, to destination: URL, shifting shift: CMTime) async throws {
        func item(_ key: String, _ value: String, wide: Bool = false) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.keySpace = .quickTimeMetadata
            item.key = key as NSString
            item.value = value as NSString
            item.dataType = (wide ? kCMMetadataBaseDataType_UTF16 : kCMMetadataBaseDataType_UTF8) as String
            return item
        }
        let asset = AVURLAsset(url: source)
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(url: destination, fileType: .mov)
        writer.metadata = [
            item("com.example.comment", "SENTINEL-COMMENT-4d20"),
            item("com.example.workflow", "SENTINEL-WORKFLOW-c1e9"),
            item("com.example.wide", "SENTINEL-WIDE-ÜMLAUT-3b8f", wide: true),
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
        // The same container writes track-level items next to the movie-level ones.
        pairs[0].1.metadata = [item("com.example.track", "SENTINEL-TRACK-77c1")]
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
                #expect(try input.append(retimed(sample, by: shift)))
            }
            input.markAsFinished()
        }
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }

    /// Moves a sample later, so the written movie's media starts at `shift` like a clip trimmed from a longer take.
    private func retimed(_ sample: CMSampleBuffer, by shift: CMTime) throws -> CMSampleBuffer {
        var count = 0
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(
            sample, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count
        )
        for index in timing.indices {
            timing[index].presentationTimeStamp = CMTimeAdd(timing[index].presentationTimeStamp, shift)
            if timing[index].decodeTimeStamp.isValid {
                timing[index].decodeTimeStamp = CMTimeAdd(timing[index].decodeTimeStamp, shift)
            }
        }
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: count, sampleTimingArray: &timing,
            sampleBufferOut: &copy
        )
        return try #require(status == noErr ? copy : nil)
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
        for track in try await asset.load(.tracks) {
            items += try await track.load(.metadata)
            for format in try await track.load(.availableMetadataFormats) {
                try await items += track.loadMetadata(for: format)
            }
        }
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
