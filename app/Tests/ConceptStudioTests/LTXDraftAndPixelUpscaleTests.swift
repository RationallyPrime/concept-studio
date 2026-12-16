import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

extension LTXClipTests {
    @Test(arguments: [0, 1])
    func singleStageDraftOmitsSecondSamplerAndPixelPromotionAndRestoresPlan(keys: Int) throws {
        var inputs: [TakeInput] = []
        if keys == 1 {
            inputs.append(TakeInput(
                role: H3CockpitGraph.Branch.startFrame.rawValue,
                slot: "startFrame",
                socket: .init(node: "88", input: "image"),
                digest: "fixture-first",
                retainedPath: "first_frame.png"
            ))
        }
        let canvas = ShotCanvas(width: 512, height: 288)
        let nodes = try LTXClip.graph(
            id: UUID(), prompt: "A blue mug slides gently across the wooden table.",
            seed: 42, frames: 121, canvas: canvas, inputs: inputs, draft: true
        )
        let graph = H3CockpitGraph.Draft(nodes)
        #expect(graph.input("video", "width") == .int(512))
        #expect(graph.input("video", "height") == .int(288))
        #expect(graph.input("video", "length") == .int(121))
        #expect(graph.input("audio", "frames_number") == .int(121))
        #expect(graph.input("decodeVideo", "samples") == .array([.string("split"), .int(0)]))
        #expect(graph.input("decodeAudio", "samples") == .array([.string("split"), .int(1)]))
        #expect((nodes["firstInPlace"] != nil) == (keys == 1))

        let samplers = nodes.pairs.filter { $0.1.objectValue?["class_type"] == .string("SamplerCustomAdvanced") }
        #expect(samplers.count == 1)
        for forbidden in [
            "refine",
            "upscale",
            "upscaler",
            "refineAV",
            "refineInPlace",
            "ic",
            "baseReference",
            "source",
        ] {
            #expect(nodes[forbidden] == nil)
        }

        // ShotPlan + ShotFrame round-trip through ltxRequest and restore.
        let root = temporaryTestDirectory("f26-draft-plan")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        try project.saveDefaultRenderModel(.ltx25)
        let scene = try project.createScene(named: "Draft Roundtrip")
        var shot = try #require(scene.shots.first)
        shot.canvas = canvas
        shot.frameCount = 121
        shot.setRenderModel(.ltx25)
        var plan = ShotPlan(writtenShot: "A blue mug slides gently across the wooden table.")
        plan.ltxDraftOnly = true
        plan.controls[ShotPlan.megapixels.fieldID] = .double(Double(512 * 288) / 1_000_000)
        if keys == 1 { plan.setSource(.picture("first.png"), for: .first) }

        let request = try plan.ltxRequest(for: shot, id: UUID(), seed: 42, inputs: inputs)
        #expect(request.ltxSingleStageDraft == true)
        #expect(ShotFrame.resolution(for: request) == canvas)
        let draftTake = TakeRecord(takeID: UUID(), shotID: shot.id, sceneRevision: 1, request: request, inputs: inputs)
        #expect(draftTake.isLTXSingleStageDraft)
        #expect(throws: StudioError.self) { _ = try draftTake.serverlessVariant }

        var restoredShot = shot
        restoredShot.canvas = ShotCanvas(width: 1024, height: 576)
        var restoredPlan = ShotPlan()
        #expect(ShotFrame.restore(from: request, to: &restoredShot, plan: &restoredPlan))
        #expect(restoredShot.canvas == canvas && restoredPlan.ltxDraftOnly == true)
    }

    @Test func draftModeRefusesLastKeyAndRequiresMatchingSingleStageGraph() throws {
        let canvas = ShotCanvas(width: 512, height: 288)
        let pairedInputs = [
            TakeInput(
                role: H3CockpitGraph.Branch.startFrame.rawValue, slot: "startFrame",
                socket: .init(node: "88", input: "image"), digest: "f1", retainedPath: "first.png"
            ),
            TakeInput(
                role: H3CockpitGraph.Branch.endFrame.rawValue, slot: "endFrame",
                socket: .init(node: "90", input: "image"), digest: "f2", retainedPath: "last.png"
            ),
        ]
        #expect(throws: StudioError.self) {
            _ = try LTXClip.graph(
                id: UUID(), prompt: "Paired draft", seed: 42, frames: 121,
                canvas: canvas, inputs: pairedInputs, draft: true
            )
        }
        let root = temporaryTestDirectory("f26-draft-guards")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        try project.saveDefaultRenderModel(.ltx25)
        let scene = try project.createScene(named: "Paired Guard")
        var shot = try #require(scene.shots.first)
        shot.canvas = canvas; shot.frameCount = 121; shot.setRenderModel(.ltx25)
        var pairedPlan = ShotPlan(writtenShot: "A blue mug slides across the table.")
        pairedPlan.ltxDraftOnly = true
        pairedPlan.setSource(.picture("first.png"), for: .first)
        pairedPlan.setSource(.picture("last.png"), for: .last)
        #expect(throws: StudioError.self) {
            _ = try pairedPlan.ltxRequest(for: shot, id: UUID(), seed: 42, inputs: pairedInputs)
        }

        // Empty/unrelated graph or two-stage graph with ltxSingleStageDraft=true must NOT count as a draft.
        let emptyReq = TakeRequest(recipeID: .clip, seed: 1, expectedFrameCount: 121, graph: [:], renderModel: .ltx25)
        #expect(!TakeRecord(takeID: UUID(), shotID: shot.id, sceneRevision: 1, request: emptyReq, inputs: [])
            .isLTXSingleStageDraft)
        let twoStageGraph = try LTXClip.graph(
            id: UUID(), prompt: "Two-stage", seed: 42, frames: 121, canvas: .init(width: 1024, height: 576), inputs: []
        )
        var mismatchedReq = TakeRequest(
            recipeID: .clip, seed: 42, expectedFrameCount: 121, graph: twoStageGraph, renderModel: .ltx25
        )
        mismatchedReq.ltxSingleStageDraft = true
        #expect(!TakeRecord(takeID: UUID(), shotID: shot.id, sceneRevision: 1, request: mismatchedReq, inputs: [])
            .isLTXSingleStageDraft)
    }

    @Test func pixelUpscaleGraphDoublesCanvasOncePinsAdapterReusesAudioAndRejectsUnsupportedCanvas() throws {
        let nodes = try LTXPixelUpscale.graph(
            id: UUID(),
            sourceFilename: "draft-b.mp4",
            prompt: "The patterned fabric moves gently under soft window light.",
            seed: 117,
            frames: 121,
            sourceSize: ShotCanvas(width: 512, height: 288),
            reusesOriginalAudio: true
        )
        let graph = H3CockpitGraph.Draft(nodes)
        #expect(graph.input("source", "file") == .string("draft-b.mp4"))
        #expect(graph.input("video", "width") == .int(1024))
        #expect(graph.input("video", "height") == .int(576))
        #expect(graph.input("video", "length") == .int(121))
        #expect(graph.input("audio", "frames_number") == .int(121))
        #expect(graph.input("noise", "noise_seed") == .int(117))
        #expect(graph.input("ic", "lora_name") == .string(LTXPixelPromotion.adapterFile))
        #expect(graph.input("ic", "strength_model") == .double(1.0))
        #expect(graph.input("baseReference", "latent_downscale_factor") == .double(2.0))
        #expect(graph.input("baseReference", "image") == .array([.string("sourceFrames"), .int(0)]))
        #expect(graph.input("movie", "fps") == .int(24))
        #expect(graph.input("movie", "audio") == .array([.string("sourceFrames"), .int(1)]))
        #expect(nodes["decodeAudio"] == nil && nodes["upscale"] == nil && nodes["refine"] == nil)
        #expect(nodes.pairs.filter { $0.1.objectValue?["class_type"] == .string("SamplerCustomAdvanced") }.count == 1)
        #expect(LTXPixelPromotion.screenedWorkerImage == nil)
        #expect(throws: StudioError.self) { try LTXPixelPromotion.requireScreenedEvidence() }

        // Unsupported canvases and missing source filename are refused cleanly.
        for bad in [
            ShotCanvas(width: 500, height: 288),
            ShotCanvas(width: 3200, height: 1800),
            ShotCanvas(width: 0, height: 288),
        ] {
            #expect(throws: StudioError.self) {
                _ = try LTXPixelUpscale.graph(
                    id: UUID(), sourceFilename: "draft.mp4", prompt: "Prompt", seed: 1, frames: 121,
                    sourceSize: bad, reusesOriginalAudio: true
                )
            }
        }
        #expect(throws: StudioError.self) {
            _ = try LTXPixelUpscale.graph(
                id: UUID(), sourceFilename: "   ", prompt: "Prompt", seed: 1, frames: 121,
                sourceSize: ShotCanvas(width: 512, height: 288), reusesOriginalAudio: true
            )
        }
    }
}

extension SceneFinishingTests {
    @Test func promotingChosenDraftOfTwoBindsExactMovieDoublesOncePreservesTimeAndTracksLadderCost() async throws {
        let root = temporaryTestDirectory("f26-promote-chosen")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        try project.saveDefaultRenderModel(.ltx25)
        let scene = try project.createScene(named: "L17 Drafts")
        let shot = try #require(scene.shots.first)

        // Deliver two distinct single-stage LTX drafts: Draft A (unchosen) and Draft B (chosen).
        let draftA = try await deliverLTXDraftTake(
            in: project, sceneID: scene.id, shotID: shot.id, fixtureName: "dialogue-9.mov",
            seed: 42, prompt: "Draft A", gpuCost: 0.04
        )
        let draftB = try await deliverLTXDraftTake(
            in: project, sceneID: scene.id, shotID: shot.id, fixtureName: "clip-121.mp4",
            seed: 117, prompt: "Draft B chosen movement", gpuCost: 0.09
        )
        try await project.commitChoice(project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: draftB.id))

        // Declining promotion spends nothing further and creates no child take.
        #expect(try project.takes(sceneID: scene.id, shotID: shot.id).count == 2)
        #expect(draftA.completedMovie?.digest != draftB.completedMovie?.digest)

        let quote = ProductionOperationQuote(
            podID: "pod-l17", lease: UUID(), combinedStart: nil, hourlyRate: 1.80, budget: 5.00
        )
        var child = try await project.freezeLTXPixelPromotion(
            sceneID: scene.id, shotID: shot.id, takeID: draftB.id, quote: quote
        )
        #expect(child.id != draftA.id && child.id != draftB.id)
        #expect(child.parentTakeID == draftB.id && child.origin == "pixel_upscale" && child.finish == nil)
        #expect(child.isLTXPixelPromotion && !child.isLTXSingleStageDraft && !child.isPromotableLTXDraft)
        #expect(child.operationTitle == "Promote draft 2× · Pixel Spatial Upscaler")
        #expect(child.cost.operationQuote == quote)
        #expect(child.cost.quoteBasis?.contains(StudioMoney.perHour(quote.hourlyRate)) == true)
        #expect(child.cost.quoteBasis?.contains(StudioMoney.format(quote.budget)) == true)

        let bound = try #require(child.inputs.first)
        #expect(child.inputs.count == 1 && bound.role == "source" && bound.sourceID == draftB.id.uuidString
            && bound.socket == .init(node: "source", input: "file")
            && bound.digest == draftB.completedMovie?.digest && bound.digest != draftA.completedMovie?.digest)

        let promo = try #require(child.pixelPromotion)
        #expect(promo.sourceTakeID == draftB.id && promo.sourceDigest == draftB.completedMovie?.digest
            && promo.sourceWidth == 512 && promo.sourceHeight == 960
            && promo.targetWidth == 1024 && promo.targetHeight == 1920
            && promo.referenceDownscaleFactor == 2.0 && promo.frameCount == 121 && promo.fps == 24
            && promo.audioTracks == 1 && promo.reusesOriginalAudio
            && promo.adapterRepo == LTXPixelPromotion.adapterRepo
            && promo.adapterFile == LTXPixelPromotion.adapterFile)

        let graph = H3CockpitGraph.Draft(child.request.graph)
        #expect(graph.input("video", "width") == .int(1024) && graph.input("video", "height") == .int(1920)
            && graph.input("baseReference", "latent_downscale_factor") == .double(2.0)
            && graph.input("movie", "audio") == .array([.string("sourceFrames"), .int(1)]))
        #expect(throws: StudioError.self) { _ = try child.serverlessVariant }

        // Unscreened drafts and Pixel 2× children cannot enter enqueueTakes.
        await MainActor.run {
            let queue = ComputeJobList()
            for gated in [draftB, child] {
                #expect(throws: StudioError.self) {
                    try queue.enqueueTakes([gated], sceneID: scene.id, in: project, budget: 5)
                }
            }
            #expect(queue.records.isEmpty)
        }

        // Saving stores a distinct child without altering the drafts or chosen take.
        child.execution.state = .done
        child.cost.gpuCost = 0.14
        _ = try project.publishNewTake(child, sceneID: scene.id)
        #expect(try project.takes(sceneID: scene.id, shotID: shot.id).count == 3)
        #expect(try project.edit(for: scene.id).chosenTakeByShot[shot.id] == draftB.id.uuidString)

        // Delivery validation accepts exact doubled size + preserved time + original audio, and rejects drift.
        let times = (0 ..< 121).map { Double($0) / 24.0 }
        func media(width: Int, height: Int, audio: Int) -> TakeMedia {
            TakeMedia(
                startSeconds: 0, frameCount: 121, frameRateNumerator: 24, frameRateDenominator: 1,
                durationSeconds: 121.0 / 24.0, presentationTimes: times, width: width, height: height,
                audioTracks: audio
            )
        }
        #expect(child.accepts(media(width: 1024, height: 1920, audio: 1)))
        #expect(!child.accepts(media(width: 512, height: 960, audio: 1)))
        #expect(!child.accepts(media(width: 1024, height: 1920, audio: 0)))

        // Landed F47 ProductionSpend totals all drafts (rejected + chosen) plus the promoted child cleanly.
        let spend = ProductionSpend(project, jobs: [])
        #expect(spend.lines.count == 3 && spend.lines.contains { $0.operation == promo.title })
        #expect(abs((spend.known ?? 0) - 0.27) < 1e-9 && abs((spend.perChoice ?? 0) - 0.27) < 1e-9)
    }

    @Test func missingSourceUnsupportedCanvasUnchosenOrTwoStageTakeRefusesPromotionWithoutNewGeneration() async throws {
        let root = temporaryTestDirectory("f26-refusals")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        try project.saveDefaultRenderModel(.ltx25)
        let scene = try project.createScene(named: "L17 Guards")
        let shot = try #require(scene.shots.first)

        let draft = try await deliverLTXDraftTake(
            in: project, sceneID: scene.id, shotID: shot.id, fixtureName: "clip-121.mp4",
            seed: 42, prompt: "Guard test", gpuCost: 0.05
        )
        let twoStage = try await deliverLTXDraftTake(
            in: project, sceneID: scene.id, shotID: shot.id, fixtureName: "clip-121.mp4",
            seed: 43, prompt: "Two-stage test", singleStage: false, gpuCost: 0.12
        )

        // 1. Unchosen draft is refused.
        await #expect(throws: StudioError.self) {
            _ = try await project.freezeLTXPixelPromotion(sceneID: scene.id, shotID: shot.id, takeID: draft.id)
        }

        // 2. Two-stage LTX take (already upscaled) cannot be promoted through Pixel 2×.
        try await project.commitChoice(project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: twoStage.id))
        await #expect(throws: StudioError.self) {
            _ = try await project.freezeLTXPixelPromotion(sceneID: scene.id, shotID: shot.id, takeID: twoStage.id)
        }

        // 3. Oversized / unsupported canvas (3200 × 1760 -> 6400 > 6208) is refused without creating a take.
        var badCanvas = draft
        let originalOutput = try #require(badCanvas.completedMovie)
        let originalMedia = try #require(originalOutput.media)
        badCanvas.outputs = [TakeOutput(
            server: originalOutput.server, role: .playable, relativePath: originalOutput.relativePath,
            format: originalOutput.format, byteCount: originalOutput.byteCount, digest: originalOutput.digest,
            downloadedAt: originalOutput.downloadedAt,
            media: TakeMedia(
                startSeconds: originalMedia.startSeconds, frameCount: originalMedia.frameCount,
                frameRateNumerator: originalMedia.frameRateNumerator,
                frameRateDenominator: originalMedia.frameRateDenominator,
                durationSeconds: originalMedia.durationSeconds, presentationTimes: originalMedia.presentationTimes,
                width: 3200, height: 1760, audioTracks: originalMedia.audioTracks
            )
        )]
        try project.saveTake(badCanvas, sceneID: scene.id)
        try await project.commitChoice(project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: draft.id))
        await #expect(throws: StudioError.self) {
            _ = try await project.freezeLTXPixelPromotion(sceneID: scene.id, shotID: shot.id, takeID: draft.id)
        }

        // 4. Restore valid receipt, then delete the decoded draft movie -> refused without new base generation.
        try project.saveTake(draft, sceneID: scene.id)
        let movieURL = try project.reviewMovieURL(originalOutput, sceneID: scene.id, shotID: shot.id, takeID: draft.id)
        try FileManager.default.removeItem(at: movieURL)
        await #expect(throws: StudioError.self) {
            _ = try await project.freezeLTXPixelPromotion(sceneID: scene.id, shotID: shot.id, takeID: draft.id)
        }
        #expect(try project.takes(sceneID: scene.id, shotID: shot.id).count == 2)
    }

    private func deliverLTXDraftTake(
        in project: ProductionProject,
        sceneID: String,
        shotID: String,
        fixtureName: String,
        seed: Int,
        prompt: String,
        singleStage: Bool = true,
        gpuCost: Double
    ) async throws -> TakeRecord {
        let takeID = UUID()
        let folder = try project.takeFolder(sceneID: sceneID, shotID: shotID, id: takeID)
        let outputs = folder.appendingPathComponent("outputs", isDirectory: true)
        try FileManager.default.createDirectory(at: outputs, withIntermediateDirectories: true)
        let ext = (fixtureName as NSString).pathExtension
        let movie = outputs.appendingPathComponent("draft.\(ext)")
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Production/\(fixtureName)")
        try FileManager.default.copyItem(at: fixture, to: movie)
        let media = try await TakeMedia.measure(movie)
        let canvas = ShotCanvas(width: media.width, height: media.height)
        let graphCanvas = singleStage ? canvas : ShotCanvas(
            width: max(64, canvas.width),
            height: max(64, canvas.height)
        )
        let graph = try LTXClip.graph(
            id: takeID, prompt: prompt, seed: seed, frames: media.frameCount,
            canvas: graphCanvas, inputs: [], draft: singleStage
        )
        var request = TakeRequest(
            recipeID: .clip, seed: seed, expectedFrameCount: media.frameCount, graph: graph,
            renderModel: .ltx25, branches: [], routes: [],
            beats: [.init(text: prompt, frameCount: media.frameCount)], reviewedPrompt: prompt,
            requestedSeconds: Double(media.frameCount) / Double(FrameGrid.fps), automaticVRAMProfile: false
        )
        if singleStage { request.ltxSingleStageDraft = true }
        var take = TakeRecord(takeID: takeID, shotID: shotID, sceneRevision: 0, request: request, inputs: [])
        take.execution.state = .done
        take.cost.gpuCost = gpuCost
        take.outputs = try [TakeOutput(
            server: CockpitComfyMovie(filename: "draft.\(ext)", subfolder: "", type: "output"),
            role: .playable,
            relativePath: ComputeJobRequest.relative(movie, within: project.directory),
            format: ext,
            byteCount: Data(contentsOf: movie).count,
            digest: RunArtifacts.sha256(of: movie),
            downloadedAt: Date(),
            media: media
        )]
        try project.saveTake(take, sceneID: sceneID)
        return take
    }
}
