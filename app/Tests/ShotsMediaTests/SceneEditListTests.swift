import AVFoundation
import Foundation
@testable import ShotsMedia
import Testing

@Suite("Final Cut edit list and local export publication", .serialized)
struct SceneEditListTests {
    @Test func xmlResolvesRepeatedAssetEscapedNamesSourceTimesGainAndDisclosedGap() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cut = try await fixture(in: folder)
        let url = try await SceneExport.write(
            cut,
            mode: .fcpxml,
            codec: .h264,
            gainDB: -2.5,
            allowGaps: true,
            to: folder
        )
        let xml = try editListXML(in: url)
        let asset = try #require(try xml.nodes(forXPath: "/fcpxml/resources/asset").onlyElement)
        // The delivered copy starts at zero, so the asset does too.
        #expect(asset.attribute(forName: "start")?.stringValue == "0s")
        #expect(asset.attribute(forName: "duration")?.stringValue == "3/8s")
        #expect(try xml.nodes(forXPath: "//format").count == 2)
        let mediaPath = try #require(try xml.nodes(forXPath: "//media-rep/@src").first?.stringValue)
        #expect(mediaPath == "media/01%20-%20A%20%3C%20B%20&%20C.mp4")
        let assetOnDisk = AVURLAsset(url: url.appendingPathComponent(mediaPath.removingPercentEncoding ?? ""))
        #expect(try await assetOnDisk.loadTracks(withMediaType: .audio).count == 1)
        let video = try #require(try await assetOnDisk.loadTracks(withMediaType: .video).first)
        #expect(try await video.load(.timeRange) == CMTimeRange(start: .zero, duration: SceneMovieFixture.time(9)))
        #expect(try xml.nodes(forXPath: "//project/@name").first?.stringValue == cut.name)
        #expect(try xml.nodes(forXPath: "//sequence/@duration").first?.stringValue == "1/2s")
        let entries = try xml.nodes(forXPath: "//spine/*").compactMap { $0 as? XMLElement }
        #expect(entries.map(\.name) == ["asset-clip", "gap", "asset-clip"])
        #expect(entries.map { $0.attribute(forName: "name")?.stringValue } ==
            ["A < B & C", "Reverse — missing media", "A < B & C"])
        #expect(entries.map { $0.attribute(forName: "offset")?.stringValue } == ["0s", "1/4s", "5/12s"])
        #expect(entries.map { $0.attribute(forName: "duration")?.stringValue } == ["1/4s", "1/6s", "1/12s"])
        #expect(entries.map { $0.attribute(forName: "start")?.stringValue } == ["1/12s", nil, "1/6s"])
        // Every clip, shifted to the copy's zero start, lies inside the copy and maps to the same source frame.
        let clips = try xml.nodes(forXPath: "//asset-clip").compactMap { $0 as? XMLElement }
        let source = try #require(cut.placements[0].source)
        #expect(source.span.start != .zero, "A zero-start source cannot show a wrong shift.")
        let copyDuration = try parse(#require(asset.attribute(forName: "duration")?.stringValue))
        for (clip, p) in zip(clips, cut.placements.filter { $0.source != nil }) {
            let start = try parse(#require(clip.attribute(forName: "start")?.stringValue))
            #expect(start >= .zero)
            #expect(start + p.range.duration <= copyDuration)
            #expect(start + source.span.start == p.range.start)
        }
        #expect(try xml.nodes(forXPath: "//asset-clip/@ref").map(\.stringValue) ==
            Array(repeating: asset.attribute(forName: "id")?.stringValue, count: 2))
        #expect(try xml.nodes(forXPath: "//adjust-volume/@amount").map(\.stringValue) == ["-2.5dB", "-2.5dB"])
        let second = try await SceneExport.write(
            cut,
            mode: .fcpxml,
            codec: .h264,
            gainDB: 0,
            allowGaps: true,
            to: folder
        )
        #expect(second != url)
        #expect(try editListXML(in: second).nodes(forXPath: "//adjust-volume").isEmpty)
        #expect(try editListXML(in: url).nodes(forXPath: "//adjust-volume").count == 2)
    }

    @Test func missingMediaAreNamedTogetherBeforeAnyOutputOrUndisclosedGap() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cut = try await fixture(in: folder)
        let url = try #require(cut.placements[0].url)
        try FileManager.default.removeItem(at: url)
        for mode in SceneExportMode.allCases {
            do {
                _ = try await SceneExport.write(
                    cut,
                    mode: mode,
                    codec: .h264,
                    gainDB: 0,
                    allowGaps: mode != .fcpxml,
                    to: folder
                )
                Issue.record("Published an incomplete cut.")
            } catch let error as ShotsMediaError {
                #expect(error.message.contains("1. A < B & C"))
                #expect(error.message.contains(url.lastPathComponent))
                #expect(error.message.contains("2. Reverse"))
                #expect(error.message.contains("3. A < B & C"))
            }
        }
        // Opting into the earlier storyboard does not opt into a source lost since preview.
        await #expect(throws: ShotsMediaError.self) {
            try await SceneExport.write(cut, mode: .fcpxml, codec: .proRes, gainDB: 0, allowGaps: true, to: folder)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func cancellationWhileWritingOnDestinationVolumeLeavesPreviousExportReadable() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cut = try await fixture(in: folder)
        let delivered = try await SceneExport.write(
            cut,
            mode: .fcpxml,
            codec: .proRes,
            gainDB: 0,
            allowGaps: true,
            to: folder
        )
        let previous = delivered.appendingPathComponent("Doorway & hall.fcpxml")
        let before = try Data(contentsOf: previous)
        let task = Task {
            try await SceneExport.publish(stem: cut.name, ext: "fcpxml", in: folder) { payload in
                try Data("<fcpxml>".utf8).write(to: payload)
                #expect(payload.deletingLastPathComponent().deletingLastPathComponent().path == folder.path)
                #expect(try Data(contentsOf: previous) == before)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try Data(contentsOf: previous) == before)
        #expect(try editListXML(in: delivered).nodes(forXPath: "//spine/*").count == 3)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
    }

    @Test func concurrentExportsPublishEachCompletePayloadAtADifferentName() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = try await withThrowingTaskGroup(of: URL.self) { group in
            for index in 0 ..< 16 {
                group.addTask {
                    try await SceneExport.publish(stem: "Scene", ext: "mov", in: folder) { staged in
                        try Data([UInt8(index)]).write(to: staged)
                    }
                }
            }
            var urls: Set<URL> = []
            for try await url in group {
                urls.insert(url)
            }
            return urls
        }
        #expect(urls.count == 16)
        #expect(try Set(urls.map { try Data(contentsOf: $0) }) == Set((0 ..< 16).map { Data([UInt8($0)]) }))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 16)
    }

    @Test func coarseSourceTicksUseOneSharedSequenceGridAndExactSourceEndpoints() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try #require(try await fixture(in: folder).placements.first?.source)
        let coarse = CMTime(value: 42, timescale: 1000)
        let p = SceneCut.Placement(
            id: UUID(),
            name: "A",
            source: source,
            range: CMTimeRange(start: source.span.start, duration: coarse),
            frameCount: 9,
            inFrame: 0,
            outFrameExclusive: 1
        )
        let cut = SceneCut(
            name: "Coarse clock",
            size: source.size,
            frameDuration: SceneMovieFixture.cadence,
            placements: [p, p]
        )
        #expect(cut.placements.map(\.offset) == [.zero, SceneMovieFixture.cadence])
        let copy = SceneEditList.Copy(name: "A", path: "media/A.mov", duration: source.span.duration)
        let xml = try SceneEditList.document(cut, gainDB: 0, copies: [source.url: copy])
        #expect(try xml.nodes(forXPath: "//asset-clip/@duration").map(\.stringValue) == ["1/24s", "1/24s"])
        // The source span starts at 1 s; the copy starts at zero.
        #expect(try xml.nodes(forXPath: "//timeMap/timept/@time").map(\.stringValue) ==
            ["0s", "1/24s", "0s", "1/24s"])
        #expect(try xml.nodes(forXPath: "//timeMap/timept/@value").map(\.stringValue) ==
            ["0s", "21/500s", "0s", "21/500s"])
    }

    @Test @MainActor func croppedPlacementKeepsItsFramingInTheEditListOverAWholeUncroppedCopy() async throws {
        let folder = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try #require(try await fixture(in: folder).placements.first?.source)
        // The upper-right quarter of the picture, then the same source uncropped.
        let crop = SceneCrop(x: 0.5, y: 0, width: 0.5, height: 0.5)
        var tight = SceneMovieFixture.placement("Tight", source: source, frames: 2 ..< 5)
        tight.crop = crop
        let wide = SceneMovieFixture.placement("Wide", source: source, frames: 5 ..< 8)
        // A wider sequence than the source, so the editor's fit and the crop's fill differ.
        let canvas = CGSize(width: 192, height: 96)
        let cut = SceneCut(
            name: "Framing", size: canvas, frameDuration: SceneMovieFixture.cadence, placements: [tight, wide]
        )
        let cropped = CGRect(
            x: crop.x * source.size.width, y: crop.y * source.size.height,
            width: crop.width * source.size.width, height: crop.height * source.size.height
        )

        // What the movie export and the review player show for the cropped placement.
        let item = try await SceneMovie.playerItem(cut)
        let instructions = try #require(item.videoComposition?.instructions as? [AVVideoCompositionInstruction])
        var rendered = CGAffineTransform.identity
        instructions[0].layerInstructions.first?
            .getTransformRamp(for: instructions[0].timeRange.start, start: &rendered, end: nil, timeRange: nil)
        let shown = cropped.applying(rendered)

        let url = try await SceneExport.write(cut, mode: .fcpxml, codec: .h264, gainDB: 0, allowGaps: false, to: folder)
        let xml = try editListXML(in: url)
        let clips = try xml.nodes(forXPath: "//asset-clip").compactMap { $0 as? XMLElement }
        #expect(clips.count == 2 && clips[1].elements(forName: "adjust-transform").isEmpty)
        let transform = try #require(clips[0].elements(forName: "adjust-transform").first)
        let scale = try #require(transform.attribute(forName: "scale")?.stringValue).split(separator: " ")
            .compactMap { Double($0) }
        let position = try #require(transform.attribute(forName: "position")?.stringValue).split(separator: " ")
            .compactMap { Double($0) }
        #expect(scale.count == 2 && position.count == 2)

        // An editor fits the source into the sequence, scales it about the centre, then moves it by percent
        // of the sequence height with y upwards. That must put the crop where the movie export shows it.
        let fit = min(canvas.width / source.size.width, canvas.height / source.size.height)
        func placed(_ point: CGPoint) -> CGPoint {
            CGPoint(
                x: canvas.width / 2 + (point.x - source.size.width / 2) * fit * scale[0]
                    + position[0] * canvas.height / 100,
                y: canvas.height / 2 + (point.y - source.size.height / 2) * fit * scale[1]
                    - position[1] * canvas.height / 100
            )
        }
        let topLeft = placed(cropped.origin)
        let bottomRight = placed(CGPoint(x: cropped.maxX, y: cropped.maxY))
        #expect(abs(topLeft.x - shown.minX) < 0.01 && abs(topLeft.y - shown.minY) < 0.01)
        #expect(abs(bottomRight.x - shown.maxX) < 0.01 && abs(bottomRight.y - shown.maxY) < 0.01)
        #expect(shown.contains(CGRect(origin: .zero, size: canvas).insetBy(dx: 0.01, dy: 0.01)))

        // Both placements share one delivered copy, still the whole uncropped picture.
        let mediaPath = try #require(try xml.nodes(forXPath: "//media-rep/@src").onlyNode?.stringValue)
        let copy = AVURLAsset(url: url.appendingPathComponent(mediaPath.removingPercentEncoding ?? ""))
        let video = try #require(try await copy.loadTracks(withMediaType: .video).first)
        #expect(try await video.load(.naturalSize) == source.size)
    }

    private func fixture(in folder: URL) async throws -> SceneCut {
        let temp = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: temp) }
        let generated = try await SceneMovieFixture.source(first: 0, count: 9, in: temp, audible: true, startFrame: 24)
        let url = folder.appendingPathComponent("A & B.mov")
        try FileManager.default.moveItem(at: generated.url, to: url)
        let media = SceneCut.Source(
            url: url,
            span: generated.span,
            size: generated.size,
            frameDuration: generated.frameDuration,
            hasAudio: generated.hasAudio
        )
        let size = SceneMovieFixture.size
        let gap = SceneCut.Placement(
            id: UUID(),
            name: "Reverse",
            source: nil,
            range: CMTimeRange(start: .zero, duration: SceneMovieFixture.time(4)),
            issue: "No chosen take.",
            frameCount: 4,
            inFrame: 0,
            outFrameExclusive: 4
        )
        return SceneCut(
            name: "Doorway & hall",
            size: size,
            frameDuration: SceneMovieFixture.cadence,
            placements: [
                SceneMovieFixture.placement("A < B & C", source: media, frames: 2 ..< 8),
                gap,
                SceneMovieFixture.placement("A < B & C", source: media, frames: 4 ..< 6),
            ]
        )
    }
}

private extension [XMLNode] {
    var onlyElement: XMLElement? {
        count == 1 ? first as? XMLElement : nil
    }

    var onlyNode: XMLNode? {
        count == 1 ? first : nil
    }
}

/// FCPXML rational seconds: `3/8s` or `2s`.
private func parse(_ text: String) throws -> CMTime {
    let parts = text.dropLast().split(separator: "/").compactMap { Int64($0) }
    return CMTime(value: parts[0], timescale: parts.count > 1 ? CMTimeScale(parts[1]) : 1)
}

/// The XML inside a delivered edit-list folder.
func editListXML(in folder: URL) throws -> XMLDocument {
    let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".fcpxml") }
    #expect(files.count == 1)
    return try XMLDocument(contentsOf: folder.appendingPathComponent(files[0]))
}
