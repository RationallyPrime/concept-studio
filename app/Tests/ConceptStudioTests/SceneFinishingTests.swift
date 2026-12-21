import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@Suite("Placement finishes")
@MainActor
struct SceneFinishingTests {
    @MainActor private struct Fixture {
        let project: ProductionProject
        let scene: PrevisScene
        let shotID: String
        let source: TakeRecord
        let sourceURL: URL
        var edit: SceneEdit

        init(in directory: URL, trimmed: Bool, dialogue: Bool = false) async throws {
            var project = try ProductionProject.create(at: directory)
            let scene = try project.createScene(named: "Cut")
            self.scene = scene
            self.project = project
            shotID = try #require(scene.shots.first).id
            source = try await ProductionMovieFixture.deliver(
                in: project,
                sceneID: scene.id,
                shotID: shotID,
                frames: 9,
                dialogue: dialogue
            )
            let choice = try await project.prepareChoice(sceneID: scene.id, shotID: shotID, takeID: source.id)
            try project.commitChoice(choice)
            sourceURL = choice.output
            try project.addToScene(shotID: shotID, sceneID: scene.id)
            let edit = try project.edit(for: scene.id)
            var copy = edit
            if trimmed {
                copy.placements[0].inFrame = 1
                copy.placements[0].outFrameExclusive = 5
            }
            copy.placements[0].finishSettings = .interpolate
            try project.updatePlacements(for: scene.id, edit: edit, placements: copy.placements)
            self.edit = copy
        }

        /// The stock finished movie is lossless 4:4:4, which macOS reads timing from but cannot decode;
        /// `finished-1-5-48fps-decodable` is the same eight frames re-encoded for a test that looks at pictures.
        func deliverFinish(movie: String = "finished-1-5-48fps") async throws -> URL {
            let output = try #require(source.playableOutput)
            let media = try #require(output.media)
            let finish = SceneFinish(
                placementID: edit.placements[0].placementID,
                sourceTakeID: source.id,
                sourceDigest: output.digest,
                trim: 1 ..< 5,
                settings: .interpolate,
                media: media
            )
            let id = UUID()
            var take = TakeRecord(
                takeID: id,
                shotID: shotID,
                sceneRevision: scene.revision,
                request: finish.request(source: "placement.mov"),
                inputs: []
            )
            take.finish = finish
            let folder = try project.finishFolder(sceneID: scene.id, id: id).appendingPathComponent("outputs")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("finished.mov")
            let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "Fixtures/Production/\(movie).mov")
            try FileManager.default.copyItem(at: file, to: url)
            take.outputs = try await [.init(
                server: .init(filename: "finished.mov", subfolder: "", type: "output"),
                role: .playable,
                relativePath: ComputeJobRequest.relative(
                    url,
                    within: project.directory
                ),
                format: "mov",
                byteCount: Data(contentsOf: url).count,
                digest: RunArtifacts.sha256(of: url),
                downloadedAt: Date(),
                media: TakeMedia.measure(url)
            )]
            take.execution.state = .done
            try project.saveTake(take, sceneID: scene.id)
            return url
        }
    }

    @Test func matchingFinishUsesWholeCollectedSpanAndExportsAtFinishedCadence() async throws {
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let f = try await Fixture(in: directory, trimmed: true)
        let file = try await f.deliverFinish()
        let reopened = try ProductionProject.open(at: directory)
        let cut = try await reopened.resolveCut(scene: f.scene, edit: f.edit)
        let p = try #require(cut.placements.first)
        #expect(p.url == file)
        #expect(p.range.start == .zero)
        let delivered = try await MediaEditor.videoTimeline(url: file)
        #expect(p.range.end == delivered.end)
        #expect(p.duration == TakeReviewTiming.shotTime(4))
        #expect(p.inFrame == 1 && p.outFrameExclusive == 5 && p.frameCount == 9)
        #expect(cut.frameDuration == CMTime(value: 1, timescale: 48))
        #expect(try await SceneMovie.composition(cut).load(.duration) == p.duration)
        let list = try await SceneExport.write(
            cut,
            mode: .fcpxml,
            codec: .proRes,
            gainDB: 0,
            allowGaps: false,
            to: directory
        )
        let xml = try editListXML(in: list)
        let src = try #require(try xml.nodes(forXPath: "//media-rep/@src").first?.stringValue)
        #expect(src.hasPrefix("media/") && !src.contains(file.lastPathComponent))
        #expect(try xml.nodes(forXPath: "//asset-clip/@start").first?.stringValue == "0s")
        #expect(try xml.nodes(forXPath: "//asset-clip/@duration").first?.stringValue == "1/6s")
        #expect(try xml.nodes(forXPath: "//format/@frameDuration").allSatisfy { $0.stringValue == "1/48s" })
        #expect(try reopened.finishes(sceneID: f.scene.id).count == 1)
        #expect(try reopened.takes(sceneID: f.scene.id, shotID: f.shotID).map(\.id) == [f.source.id])
    }

    @Test func interpolationKeepsTheEditGridOfNeighboringPlacements() {
        // Two 30 fps frames are rounded to 2/24 s by P4. Rounding at the new output cadence would shorten this to 3/48
        // s.
        let span = CMTimeRange(start: .zero, duration: CMTime(value: 2, timescale: 30))
        let neighbor = SceneCut.Placement(
            id: UUID(),
            name: "Neighbor",
            source: nil,
            range: span,
            frameCount: 2,
            inFrame: 0,
            outFrameExclusive: 2
        )
        let grid = TakeReviewTiming.shotTime(1)
        let cut = SceneCut(
            name: "Cadence",
            size: CGSize(width: 64, height: 32),
            frameDuration: CMTime(value: 1, timescale: 48),
            editFrameDuration: grid,
            placements: [neighbor, neighbor]
        )
        #expect(cut.placements[1].offset == TakeReviewTiming.shotTime(2))
        #expect(cut.duration == TakeReviewTiming.shotTime(4))
        #expect(cut.withCanvas(CGSize(width: 128, height: 64)).duration == cut.duration)
    }

    @Test(arguments: ["trim", "settings", "choice", "sourceBytes", "finishedBytes"])
    func changedCutOrDamagedMediaReturnsToOriginalSource(_ change: String) async throws {
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let f = try await Fixture(in: directory, trimmed: true)
        var edit = f.edit
        var expected = f.sourceURL
        switch change {
        case "trim": edit.placements[0].inFrame = 2
        case "settings": edit.placements[0].finishSettings = .upscale
        case "choice":
            let other = try await ProductionMovieFixture.deliver(
                in: f.project,
                sceneID: f.scene.id,
                shotID: f.shotID,
                frames: 9
            )
            let choice = try await f.project.prepareChoice(sceneID: f.scene.id, shotID: f.shotID, takeID: other.id)
            try f.project.commitChoice(choice)
            expected = choice.output
            edit = choice.proposed
        default: break
        }
        if change != "choice" { try f.project.updatePlacements(
            for: f.scene.id,
            edit: f.edit,
            placements: edit.placements
        ) }
        // Collection can finish after the placement has changed. Its original trim still owns its output.
        let file = try await f.deliverFinish()
        if change == "finishedBytes" || change == "sourceBytes" {
            let handle = try FileHandle(forWritingTo: change == "finishedBytes" ? file : f.sourceURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data([0]))
            try handle.close()
        }
        let cut = try await f.project.resolveCut(scene: f.scene, edit: edit)
        #expect(cut.placements.first?.url == expected)
        #expect(cut.placements.first?.finishStatus?
            .contains(change == "finishedBytes" ? "Restore" : "out of date") == true)
        #expect(try f.project.finishes(sceneID: f.scene.id).first?.finish?.trim == 1 ..< 5)
        #expect(cut.frameDuration == TakeReviewTiming.shotTime(1))
    }

    @Test(arguments: [false, true]) func extractContainsOnlySelectedFramesBeforeStaging(dialogue: Bool) async throws {
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let f = try await Fixture(in: directory, trimmed: true, dialogue: dialogue)
        let take = try await f.project.freezeFinish(
            scene: f.scene,
            edit: f.edit,
            placementID: f.edit.placements[0].placementID
        )
        #expect(take.inputs.count == 1)
        let input = try #require(take.inputs.first)
        let movie = f.project.directory.appendingPathComponent(input.retainedPath)
        let media = try await TakeMedia.measure(movie)
        #expect(media.matchesClock(count: 4, fps: 24))
        #expect(media.audioTracks == (dialogue ? 1 : 0))
        // Compare the complete encoded picture of each independently decodable numbered frame.
        // A shifted range of exactly four frames has the same clock but different picture bytes.
        let sourcePictures = try await packets(f.sourceURL, type: .video)
        let stagedPictures = try await packets(movie, type: .video)
        #expect(stagedPictures == Array(sourcePictures[1 ..< 5]))
        if dialogue {
            // The fixture has 24 kHz mono Int16 PCM, exactly 2,000 bytes per source picture.
            let original = try await Data(packets(f.sourceURL, type: .audio).joined())
            let trimmed = try await Data(packets(movie, type: .audio).joined())
            #expect(trimmed == original[2000 ..< 10000])
        }
        #expect(input.digest != take.finish?.sourceDigest)
        #expect(take.finish?.sourceTakeID == f.source.id)
        #expect(take.request.expectedFrameCount == 8)
    }

    private func packets(_ movie: URL, type: AVMediaType) async throws -> [Data] {
        let asset = AVURLAsset(url: movie)
        let tracks = try await asset.loadTracks(withMediaType: type)
        let output = try AVAssetReaderTrackOutput(track: #require(tracks.first), outputSettings: nil)
        let reader = try AVAssetReader(asset: asset)
        reader.add(output)
        try #require(reader.startReading())
        var samples: [Data] = []
        while let sample = output.copyNextSampleBuffer() {
            guard sample.numSamples > 0, let block = sample.dataBuffer else { continue }
            var bytes = Data(count: block.dataLength)
            try bytes.withUnsafeMutableBytes { try block.copyDataBytes(to: $0) }
            samples.append(bytes)
        }
        try #require(reader.status == .completed)
        return samples
    }

    @Test func estimateUsesComparableCompletedFinishesOnTheQuotedLease() async throws {
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let f = try await Fixture(in: directory, trimmed: true)
        _ = try await f.deliverFinish()
        var take = try #require(try f.project.finishes(sceneID: f.scene.id).first)
        let quote = ProductionOperationQuote(podID: "render", lease: UUID(), hourlyRate: 3.6, budget: 5)
        take.execution.podID = quote.podID
        take.execution.remoteStartedAt = Date(timeIntervalSince1970: 100)
        take.execution.remoteFinishedAt = Date(timeIntervalSince1970: 110)
        take.cost.operationQuote = quote
        let unknownCache = take
        let outputNode = take.request.stage.outputNodeID
        take.execution.readHistory(["status": .object(["messages": .array([
            .array([.string("execution_cached"), .object(["nodes": .array([])])]),
        ])])], outputNode: outputNode)
        var cached = take
        cached.execution.readHistory(["status": .object(["messages": .array([
            .array([.string("execution_cached"), .object(["nodes": .array([.string(outputNode)])])]),
        ])])], outputNode: outputNode)
        var slower = take
        slower.execution.remoteFinishedAt = Date(timeIntervalSince1970: 120)
        var pending = take
        pending.execution.state = .collecting
        var oldLease = take
        oldLease.cost.operationQuote = ProductionOperationQuote(
            podID: quote.podID,
            lease: UUID(),
            hourlyRate: 3.6,
            budget: 5
        )
        let size = CGSize(width: 64, height: 32)
        func estimate(
            _ records: [TakeRecord],
            frames: Int = 4,
            source: CGSize? = nil,
            settings: SceneFinish.Settings = .interpolate
        ) -> ShotRenderEstimate? {
            SceneFinish.estimate(
                attempts: records,
                quote: quote,
                settings: settings,
                sourceSize: source ?? size,
                frames: frames
            )
        }
        let value = try #require(estimate([oldLease, pending, unknownCache, cached, take, slower]))
        #expect(value.seconds == 10 ... 20)
        #expect(value.dollars == 0.01 ... 0.02)
        #expect(value.samples == 2)
        #expect(quote.description(estimate: value).contains("2 comparable finishes on this lease"))
        #expect(quote.description(estimate: nil).contains("unmeasured"))
        #expect(estimate([oldLease, pending, unknownCache, cached]) == nil)
        #expect(estimate([take], frames: 5) == nil)
        #expect(estimate([take], source: CGSize(width: 32, height: 32)) == nil)
        #expect(estimate([take], settings: .upscale) == nil)
    }

    @Test func repeatedPlacementsGetIndependentInterpolationInputsAndUpscaleTargets() async throws {
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let f = try await Fixture(in: directory, trimmed: false)
        var edit = f.edit
        let second = edit.append(shotID: f.shotID)
        edit.placements[1].finishSettings = .upscale
        try f.project.updatePlacements(for: f.scene.id, edit: f.edit, placements: edit.placements)
        let records = try await [
            f.project.freezeFinish(scene: f.scene, edit: edit, placementID: edit.placements[0].placementID),
            f.project.freezeFinish(scene: f.scene, edit: edit, placementID: second),
        ]
        #expect(records.map(\.inputs.count) == [1, 1])
        #expect(records[0].inputs[0].sourceID != records[1].inputs[0].sourceID)
        #expect(records[0].id != records[1].id)
        #expect(records.map(\.request.expectedFrameCount) == [18, 9])
        #expect(records.map { $0.finish?.targetWidth } == [64, 128])
        #expect(records.map { $0.finish?.targetRate } == [48, 24])
        #expect(records.map { $0.request.graph["71"]?.objectValue?["class_type"]?.stringValue }
            == ["StudioInterpolatePlacement", "StudioUpscalePlacement"])
    }
}

/// Keeps the pictures an editorial review request carried.
private actor ReviewPictureRecorder: ModelClient {
    nonisolated let requestedModel = "editorial-review-fixture"
    private(set) var pictures: [Data] = []

    func request(
        instructions _: String, messages: [ChatMessage], output _: OutputRequest, settings _: RequestSettings,
        onPartialText _: (@Sendable (String) async -> Void)?
    ) async throws -> ModelReply {
        pictures = messages.flatMap(\.content).compactMap { part in
            if case let .image(data, _) = part { return data }
            return nil
        }
        return ModelReply(text: """
        {"summary": "One placement.", "notes": [{
          "placementIndex": 0, "title": "Opening", "body": "Check the first frame.",
          "startOffsetFrames": null, "endOffsetFrames": null, "alternatives": []
        }]}
        """, servedModel: requestedModel)
    }
}

extension SceneFinishingTests {
    /// The placement is trimmed to start at frame 1 of its take, and its collected finish starts at zero.
    @Test func assistantReviewOfATrimmedFinishedPlacementSeesTheFinishedMoviesFirstFrame() async throws {
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let f = try await Fixture(in: directory, trimmed: true)
        let finished = try await f.deliverFinish(movie: "finished-1-5-48fps-decodable")
        let project = try ProductionProject.open(at: directory)
        let cut = try await project.resolveCut(scene: f.scene, edit: f.edit)
        #expect(cut.placements.first?.url == finished)

        let recorder = ReviewPictureRecorder()
        _ = try await EditorialReviewAssistant.reviewCut(
            project: project, scene: f.scene, edit: f.edit, cut: cut, using: ResolvedEndpoint(client: recorder)
        )
        let first = try await MediaEditor.png(MediaEditor.frame(url: finished, at: .zero, pixels: 512).image)
        #expect(await recorder.pictures == [first])
    }
}
