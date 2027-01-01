import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import ImageIO
import SwiftUI
import Testing

@Suite("Production repair marks, masks and requests")
@MainActor
struct TakeRepairTests {
    @Test func workerAcceptsThePodGraphsWithDigestNamedInputs() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Worker contract")
        let shot = try #require(scene.shots.first?.id)
        let parent = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: shot, frames: 9, dialogue: true
        )
        let output = try #require(parent.completedMovie)
        let media = try #require(output.media)
        let movie = output.digest + ".mov"
        let region = RepairRegion(sourceWidth: 64, sourceHeight: 32, x: 4, y: 7, width: 8, height: 16)
        var graphs = [JSONValue]()
        for operation in TakeRepair.Operation.allCases where !operation.requiresFixedBox {
            let repair = try TakeRepair(
                operation: operation, frames: 2 ..< 5, output: output, change: "Open the hand.",
                region: operation == .region ? region : nil
            )
            var graph = try H3CockpitGraph.Draft(repair.graph(seed: parent.request.seed))
            if operation == .dialogue {
                graph.set("71", "source", .string(movie))
                graph.set("71", "audio", .string(String(repeating: "a", count: 64) + ".wav"))
            } else {
                #expect(graph.input("30", "denoise") == .double(operation == .region ? 0.6 : 0.85))
                #expect(graph.input("71", "images") == .array([.string("33"), .int(0)]))
                graph.set("10", "source", .string(movie))
                if operation == .region {
                    graph.set("11", "image", .string(String(repeating: "b", count: 64) + ".png"))
                } else {
                    #expect(graph.nodes["11"] == nil && graph.input("20", "mask") == nil)
                }
            }
            graphs.append(.object(graph.nodes))
        }
        for setting in SceneFinish.Settings.allCases {
            let finish = SceneFinish(
                placementID: nil, sourceTakeID: parent.id, sourceDigest: output.digest,
                trim: 0 ..< media.frameCount, settings: setting, media: media
            )
            graphs.append(.object(finish.request(source: movie).graph))
        }
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.currentDirectoryURL = repo.appendingPathComponent("pod/scripts")
        process.arguments = [
            "python3",
            "-c",
            """
            import json, sys
            from pathlib import Path
            from render_serverless import check_graph, inputs_for
            template = json.loads(Path(sys.argv[1]).read_bytes())
            for graph in json.loads(sys.argv[2]):
                check_graph(graph, template)
                assert sys.argv[3] in inputs_for(graph)
            """,
            repo.appendingPathComponent("app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json").path,
            JSONValue.array(graphs).pythonDumps(),
            movie,
        ]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test func regionUsesSourcePixelsAfterResizingAndClipsAtLetterbox() throws {
        let a = RepairRegion.selection(
            from: .init(x: 64, y: 80),
            to: .init(x: 32, y: 36),
            in: .init(width: 128, height: 128),
            width: 64,
            height: 32
        )
        let region = try #require(a)
        #expect(region == RepairRegion(sourceWidth: 64, sourceHeight: 32, x: 16, y: 2, width: 16, height: 22))
        #expect(region.rect(in: CGSize(width: 256, height: 256)) == CGRect(x: 64, y: 72, width: 64, height: 88))
        #expect(RepairRegion.selection(
            from: .zero,
            to: .init(x: 16, y: 16),
            in: .init(width: 128, height: 128),
            width: 64,
            height: 32
        ) == nil)
        let clipped = RepairRegion.selection(
            from: .zero,
            to: .init(x: 24, y: 40),
            in: .init(width: 128, height: 128),
            width: 64,
            height: 32
        )
        #expect(clipped == RepairRegion(sourceWidth: 64, sourceHeight: 32, x: 0, y: 0, width: 12, height: 4))
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try ProductionProject.create(at: root)
        let mask = try region.retainMask(in: project)
        let file = root.appendingPathComponent(mask.retainedPath)
        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let data = try #require(image.dataProvider?.data)
        let pixels = try #require(CFDataGetBytePtr(data))
        #expect(image.width == 64 && image.height == 32 && image.bitsPerPixel == 8)
        for row in 0 ..< image.height {
            for col in 0 ..< image.width {
                let inside = (16 ..< 32).contains(col) && (2 ..< 24).contains(row)
                let value = pixels[row * image.bytesPerRow + col]
                #expect((value > 0) == inside)
                if (18 ..< 30).contains(col), (4 ..< 22).contains(row) { #expect(value == 255) }
            }
        }
    }

    @Test func handRepairBlendsInsideTheBoxAndKeepsPictureEdgesSolid() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try ProductionProject.create(at: root)
        func values(_ region: RepairRegion, row: Int) throws -> [UInt8] {
            let mask = try region.retainMask(in: project)
            let file = root.appendingPathComponent(mask.retainedPath)
            let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            let data = try #require(image.dataProvider?.data)
            let pixels = try #require(CFDataGetBytePtr(data))
            return (0 ..< image.width).map { pixels[row * image.bytesPerRow + $0] }
        }
        let hand = RepairRegion(sourceWidth: 384, sourceHeight: 672, x: 164, y: 348, width: 114, height: 150)
        let row = try values(hand, row: 410)
        #expect(row[163] == 0 && row[278] == 0)
        #expect(row[180 ... 261].allSatisfy { $0 == 255 })
        #expect(row[164 ..< 180].elementsEqual(row[262 ..< 278].reversed()))
        for col in 164 ... 180 {
            #expect((1 ... 23).contains(Int(row[col]) - Int(row[col - 1])))
        }
        var custom = hand
        custom.featherPixels = 0
        let hard = try values(custom, row: 410)
        #expect(hard[163] == 0 && hard[164] == 255 && hard[277] == 255 && hard[278] == 0)
        custom.featherPixels = 1
        let soft = try values(custom, row: 410)
        #expect(soft[163] == 0 && soft[164] == 128 && soft[165] == 255 && soft[278] == 0)
        for invalid in [-1, custom.maximumFeather + 1] {
            custom.featherPixels = invalid
            #expect(throws: StudioError.self) { try custom.retainMask(in: project) }
        }
        let top = try values(hand, row: 348)
        #expect(top[220] == row[164])
        let corner = RepairRegion(sourceWidth: 64, sourceHeight: 32, x: 0, y: 0, width: 36, height: 32)
        #expect(try values(corner, row: 0).first == 255)
        #expect(try values(corner, row: 31).first == 255)
        let dot = RepairRegion(sourceWidth: 64, sourceHeight: 32, x: 3, y: 8, width: 1, height: 1)
        #expect(try values(dot, row: 8)[3] == 255)
    }

    @Test(arguments: ["H3ForgeRenoiseWindow", "H3ForgeRenoiseStitch"])
    func refusesMissingMaskedNodeBeforeSubmission(missing: String) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Missing nodes")
        let shot = try #require(scene.shots.first?.id)
        let parent = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot, frames: 9)
        let region = RepairRegion(sourceWidth: 64, sourceHeight: 32, x: 8, y: 2, width: 12, height: 4)
        let take = try await project.freezeRepair(
            parentID: parent.id, sceneID: scene.id, shotID: shot, operation: .region,
            frames: 1 ..< 4, change: "Fix", region: region
        )
        var inventory = JSONObject()
        for (_, node) in take.request.graph.pairs {
            let kind = try #require(node.objectValue?["class_type"]?.stringValue)
            let keys = try #require(node.objectValue?["inputs"]?.objectValue?.keys)
            let fields = JSONObject(keys.map { ($0, .array([.string("*")])) })
            inventory[kind] = .object(["input": .object(["required": .object(fields)])])
        }
        try ProductionGraphCapabilities.validate(take, info: inventory)
        inventory[missing] = nil
        #expect { try ProductionGraphCapabilities.validate(take, info: inventory) } throws: { error in
            error.localizedDescription.contains("required node " + missing)
        }
    }

    @Test func repairEstimateNeedsUncachedComparableWorkOnTheCurrentLease() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Arrival")
        let shot = try #require(scene.shots.first?.id)
        let parent = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot, frames: 9)
        var repair = try await project.freezeRepair(
            parentID: parent.id, sceneID: scene.id, shotID: shot, operation: .span, frames: 1 ..< 4, change: "Turn"
        )
        let quote = ProductionOperationQuote(podID: "render", lease: UUID(), hourlyRate: 3.6, budget: 5)
        repair.cost.operationQuote = quote
        repair.execution.state = .done
        repair.execution.podID = quote.podID
        repair.execution.remoteStartedAt = Date(timeIntervalSince1970: 100)
        repair.execution.remoteFinishedAt = Date(timeIntervalSince1970: 110)
        repair.execution.outputWasCached = false
        func estimate(_ op: TakeRepair.Operation = .span, frames: Range<Int> = 2 ..< 5) -> ShotRenderEstimate? {
            TakeRepair.estimate(attempts: [repair], parent: parent, operation: op, frames: frames, quote: quote)
        }
        #expect(estimate()?.seconds == 10 ... 10)
        #expect(estimate(.region) == nil)
        #expect(estimate(frames: 2 ..< 6) == nil)
        repair.execution.outputWasCached = true
        #expect(estimate() == nil)
        repair.execution.outputWasCached = false
        repair.cost.operationQuote = nil
        #expect(estimate() == nil)
    }

    @Test func dialogueFreezesExactWAVAndMixBoundariesBeforeQueueing() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Dialogue")
        let shot = try #require(scene.shots.first?.id)
        let parent = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: shot, frames: 9, dialogue: true
        )
        let recording = root.appendingPathComponent("line.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3000))
        buffer.frameLength = 3000
        let channel = try #require(buffer.floatChannelData?[0])
        for index in 0 ..< 3000 {
            channel[index] = Float(sin(Double(index) / 13)) * 0.25
        }
        try AVAudioFile(forWriting: recording, settings: format.settings).write(from: buffer)
        await #expect(throws: StudioError.self) {
            try await project.freezeRepair(
                parentID: parent.id,
                sceneID: scene.id,
                shotID: shot,
                operation: .dialogue,
                frames: 4 ..< 6,
                change: "Line",
                recording: recording
            )
        }
        let repair = try await project.freezeRepair(
            parentID: parent.id,
            sceneID: scene.id,
            shotID: shot,
            operation: .dialogue,
            frames: 4 ..< 7,
            change: "Line",
            recording: recording
        )
        let roomy = try await project.freezeRepair(
            parentID: parent.id, sceneID: scene.id, shotID: shot, operation: .dialogue,
            frames: 3 ..< 8, change: "Line", recording: recording
        )
        #expect(roomy.repair?.recordingDuration == 0.125)
        let sent = try AVAudioFile(forReading: root.appendingPathComponent(#require(roomy.inputs.last).retainedPath))
        let heard = try #require(AVAudioPCMBuffer(pcmFormat: sent.processingFormat, frameCapacity: 6000))
        try sent.read(into: heard)
        let samples = try #require(heard.floatChannelData?[0])
        #expect(sent.length == 5000 && sent.fileFormat.sampleRate == 24000)
        #expect((0 ..< 3000).allSatisfy { samples[$0] == channel[$0] })
        #expect((3000 ..< 5000).allSatisfy { samples[$0] == 0 })
        let audio = try #require(repair.inputs.last)
        let digest = try RunArtifacts.sha256(of: recording)
        #expect(audio.role == "dialogue" && audio.digest == digest)
        #expect(repair.request.controls["71.first_frame"] == .int(4))
        #expect(repair.request.controls["71.end_frame"] == .int(7))
        #expect(repair.repair?.change == "Line" && repair.repair?.sourceMedia.audioTracks == 1)
        let output = try #require(parent.playableOutput)
        let movie = root.appendingPathComponent(output.relativePath)
        let media = try #require(output.media)
        let timing = try #require(TakeReviewTiming(media: media))
        let clock = TakeReviewClock()
        clock.compareRepair(
            parent: .init(id: parent.id, url: movie, timing: timing, audioTracks: 1),
            child: .init(id: repair.id, url: movie, timing: timing, audioTracks: 1),
            frames: 4 ..< 7, plannedFrames: 9
        )
        #expect(clock.frame == 4 && clock.marked == 4 ..< 7 && clock.selected == repair.id)
        #expect(clock.displayedReels.map(\.id) == [parent.id, repair.id])
        #expect(clock.audible?.reel == repair.id)
        clock.configure(clock.reels, plannedFrames: 9)
        #expect(clock.audible?.reel == repair.id && clock.frame == 4 && clock.marked == 4 ..< 7)
        try Data().write(to: recording)
        #expect(try RunArtifacts.sha256(of: root.appendingPathComponent(audio.retainedPath)) == audio.digest)
    }

    @Test func refusesEmptyOutsideIncompatibleAndChangedSourceBeforeQueuing() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Marks")
        let shot = try #require(scene.shots.first?.id)
        let parent = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot, frames: 9)
        let output = try #require(parent.playableOutput)
        func repair(_ range: Range<Int>, _ op: TakeRepair.Operation, region: RepairRegion? = nil) throws -> TakeRepair {
            try TakeRepair(operation: op, frames: range, output: output, change: "Correct the pose.", region: region)
        }
        #expect(throws: StudioError.self) { try repair(5 ..< 5, .span) }
        #expect(throws: StudioError.self) { try repair(8 ..< 10, .span) }
        #expect(throws: StudioError.self) { try repair(0 ..< 1, .region) }
        let other = RepairRegion(sourceWidth: 32, sourceHeight: 32, x: 0, y: 0, width: 8, height: 8)
        #expect(throws: StudioError.self) { try repair(0 ..< 2, .region, region: other) }
        #expect(throws: StudioError.self) { try repair(0 ..< 2, .dialogue) }
        let region = RepairRegion(sourceWidth: 64, sourceHeight: 32, x: 8, y: 1, width: 16, height: 10)
        let result = try await project.freezeRepair(
            parentID: parent.id,
            sceneID: scene.id,
            shotID: shot,
            operation: .region,
            frames: 2 ..< 5,
            change: "Fix",
            region: region
        )
        let graph = H3CockpitGraph.Draft(result.request.graph)
        #expect(graph.input("20", "frame_start") == .int(2) && graph.input("20", "frame_end") == .int(4))
        #expect(graph.input("20", "ramp_frames") == .int(0) && graph.input("20", "mask_feather") == .int(0))
        #expect(graph.input("20", "mask") == .array([.string("11"), .int(0)]))
        #expect(graph.input("21", "prompt") == .string("Fix") && graph.input("30", "seed") == .int(parent.request.seed))
        #expect(result.inputs.map(\.role) == ["source", "mask"])
        let media = try #require(output.media)
        #expect(result.repair?.accepts(media) == true)
        try Data("Changed parent".utf8).write(to: root.appendingPathComponent(output.relativePath))
        await #expect(throws: StudioError.self) {
            try await project.freezeRepair(
                parentID: parent.id,
                sceneID: scene.id,
                shotID: shot,
                operation: .span,
                frames: 0 ..< 2,
                change: "Fix"
            )
        }
        #expect(try project.takes(sceneID: scene.id, shotID: shot).map(\.id) == [parent.id])
    }
}

@MainActor
extension CockpitComfyClientTests {
    @Test func retryUsesTheSameInwardFadeWithoutGrowingTheMaskOnTheWorker() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Cuff")
        let shot = scene.shots[0].id
        let parent = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot, frames: 9)
        let box = RepairRegion(sourceWidth: 64, sourceHeight: 32, x: 5, y: 3, width: 24, height: 16, featherPixels: 4)
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults)
        session.advancedUser = true
        let sheet = ShotControls(content: TakeRepairSheet(
            session: session, project: project, sceneID: scene.id, parent: parent,
            frames: 2 ..< 5, retry: nil, operation: .constant(.region), attempts: [],
            queued: { _ in }, region: box
        ))
        defer { sheet.close() }
        try await sheet.requireText("Feather 4 px inside the box")
        try await sheet.press("Automatic")
        try await sheet.requireText("Feather 2 px inside the box")
        var failed = try await project.freezeRepair(
            parentID: parent.id, sceneID: scene.id, shotID: shot, operation: .region, frames: 2 ..< 5,
            change: "Cuff", region: box
        )
        failed.execution.state = .failed
        try project.saveTake(failed, sceneID: scene.id)
        let reopened = try ProductionProject.open(at: root)
        let retry = try await reopened.retryRepair(failed, sceneID: scene.id)
        #expect(retry.repair?.region == box)
        let digest = try #require(failed.inputs.first { $0.role == "mask" }?.digest)
        #expect(retry.inputs.first { $0.role == "mask" }?.digest == digest)
        #expect(retry.request.controls["20.mask_feather"] == .int(0))
        #expect(retry.request.controls["20.mask_grow"] == .int(0))
    }

    @Test func repairRetryAndRepeatCollectionPreserveTheChosenParent() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Retake")
        let shot = try #require(scene.shots.first?.id)
        let parent = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot, frames: 9)
        try await project.commitChoice(project.prepareChoice(sceneID: scene.id, shotID: shot, takeID: parent.id))
        let original = try project.edit(for: scene.id)
        var failed = try await project.freezeRepair(
            parentID: parent.id, sceneID: scene.id, shotID: shot, operation: .span, frames: 2 ..< 5, change: "New pose"
        )
        failed.execution.state = .failed
        try project.saveTake(failed, sceneID: scene.id)
        var retry = try await project.retryRepair(failed, sceneID: scene.id)
        #expect(retry.id != failed.id && retry.parentTakeID == parent.id && retry.repair?.frames == 2 ..< 5)
        #expect(retry.request.graph == failed.request.graph && retry.request.seed == parent.request.seed)
        #expect(try project.edit(for: scene.id) == original)

        let endpoint = try #require(URL(string: "https://render.invalid"))
        let file = CockpitComfyMovie(filename: "child.mov", subfolder: "", type: "output")
        retry.execution.server = endpoint
        retry.execution.submittedAt = Date()
        retry.execution.promptID = "p"
        retry.execution.remoteOutputs = [file]
        try project.saveTake(retry, sceneID: scene.id)
        let relative = try #require(parent.playableOutput?.relativePath)
        let stub = try CockpitComfyTestProtocol.session(replies: [
            .init(
                status: 200,
                headers: ["Content-Type": "video/quicktime"],
                body: Data(contentsOf: root.appendingPathComponent(relative))
            ),
        ])
        defer { stub.invalidateAndCancel() }
        let renderer = try TakeRenderer(
            project: project,
            sceneID: scene.id,
            endpoint: endpoint,
            jobs: ComputeJobList(),
            session: stub
        )
        try await renderer.resume(retry)
        try await renderer.resume(retry)
        let done = try project.take(sceneID: scene.id, shotID: shot, id: retry.id)
        #expect(done.execution.state == .done && done.playableOutput?.media?.frameCount == 9)
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.map { $0.url?.lastPathComponent } } == ["view"])
        #expect(try project.edit(for: scene.id) == original)
        try await project.commitChoice(project.prepareChoice(sceneID: scene.id, shotID: shot, takeID: retry.id))
        #expect(try project.edit(for: scene.id).chosenTakeByShot[shot] == retry.id.uuidString)
    }
}
