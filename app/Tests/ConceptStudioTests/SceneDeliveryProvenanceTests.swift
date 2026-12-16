import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

extension SceneEditResolutionTests {
    @Test func pureLTXCutReportsSingleEngineActiveRangesTermsAndRedactsPrivateData() async throws {
        let root = temporaryTestDirectory("f48-pure-ltx-secret-folder")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Pure LTX")
        let keptShot = try #require(scene.shots.first)
        var removedShot = keptShot
        removedShot.id = "removed-h3-shot"
        removedShot.name = "Cut from edit"
        scene.shots.append(removedShot)
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )
        project = try ProductionProject.open(at: root)

        let ltxTake = try await deliverProvenanceTake(
            in: project, sceneID: scene.id, shotID: keptShot.id, model: .ltx25, frames: 9,
            prompt: "SECRET_PROMPT_DO_NOT_LEAK",
            extraControls: ["token_note": .string("hf_secret_token_999")],
            inputs: []
        )
        let removedH3Take = try await deliverProvenanceTake(
            in: project, sceneID: scene.id, shotID: removedShot.id, model: .h3, frames: 9,
            prompt: "Removed H3 shot", inputs: []
        )
        let keptChoice = try await project.prepareChoice(sceneID: scene.id, shotID: keptShot.id, takeID: ltxTake.id)
        try project.commitChoice(keptChoice)
        let removedChoice = try await project.prepareChoice(
            sceneID: scene.id, shotID: removedShot.id, takeID: removedH3Take.id
        )
        try project.commitChoice(removedChoice)

        // Keep ONLY keptShot (trimmed 2..<7) in edit.placements; exclude removedShot.
        let baseEdit = try project.edit(for: scene.id)
        let trimmed = SceneEdit.Placement(
            placementID: UUID(), shotID: keptShot.id, inFrame: 2, outFrameExclusive: 7
        )
        try project.updatePlacements(for: scene.id, edit: baseEdit, placements: [trimmed])
        let edit = try project.edit(for: scene.id)
        let cut = try await project.resolveCut(scene: scene, edit: edit)

        let report = project.deliveryProvenance(
            scene: scene, edit: edit, cut: cut, exportMode: .movie, exportCodec: .proRes
        )
        #expect(report.enginesUsed.map(\.id) == [ShotRenderModel.ltx25.rawValue])
        #expect(report.enginesUsed.first?.licenseID == "ltx-2.x-community-license-agreement")
        #expect(report.enginesUsed.first?.licenseURL?.contains("Lightricks/LTX-2") == true)
        #expect(report.unknownEntries.isEmpty)
        #expect(report.placements.count == 1)
        #expect(report.placements[0].shotName == keptShot.name)
        #expect(report.placements[0].inFrame == 2 && report.placements[0].outFrameExclusive == 7)
        #expect(report.disclaimer.contains("Lineage report only"))

        // Verify sanitized local receipt omits private paths, credentials, prompts, and internal Studio settings.
        let receiptURL = try project.saveLocalDeliveryProvenanceReceipt(
            report, sceneID: scene.id, exportedStem: "Pure LTX"
        )
        let rawText = try String(contentsOf: receiptURL, encoding: .utf8)
        #expect(!rawText.contains(root.path))
        #expect(!rawText.contains("f48-pure-ltx-secret-folder"))
        #expect(!rawText.contains("SECRET_PROMPT_DO_NOT_LEAK"))
        #expect(!rawText.contains("hf_secret_token_999"))
        #expect(!rawText.contains("reviewedPrompt"))
        #expect(!rawText.contains("retainedPath"))
    }

    @Test func mixedCutWithLTXDerivedFromH3ReportsBothEnginesAncestorsAndKeepsExportClean() async throws {
        let root = temporaryTestDirectory("f48-mixed-h3-ltx")
        let exportFolder = temporaryTestDirectory("f48-export-out")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: exportFolder)
        }
        try FileManager.default.createDirectory(at: exportFolder, withIntermediateDirectories: true)
        let setup = try await makeMixedH3ToLTXCut(at: root)

        let exported = try await SceneExport.write(
            setup.cut, mode: .movie, codec: .proRes, gainDB: 0, allowGaps: false, to: exportFolder
        )
        let deliveredFiles = try FileManager.default.contentsOfDirectory(atPath: exportFolder.path)
        #expect(deliveredFiles == [exported.lastPathComponent])

        let report = setup.project.deliveryProvenance(
            scene: setup.scene, edit: setup.edit, cut: setup.cut, exportMode: .movie, exportCodec: .proRes
        )
        #expect(report.enginesUsed.map(\.id) == [ShotRenderModel.ltx25.rawValue, ShotRenderModel.h3.rawValue])
        #expect(report.enginesUsed.map(\.licenseID) == [
            "ltx-2.x-community-license-agreement",
            "minimax-h3-community-license-agreement",
        ])
        #expect(report.placements.count == 1)
        let placementReport = report.placements[0]
        #expect(placementReport.shotName == "LTX Reverse")
        #expect(placementReport.inFrame == 1 && placementReport.outFrameExclusive == 8)
        #expect(placementReport.ancestors.map(\.relation) == ["parent", "startFrame_from_take"])
        #expect(placementReport.ancestors.contains { $0.engineID == ShotRenderModel.h3.rawValue })
        #expect(placementReport.adapters.first?.hubSources.first?.repo == "artist/nora-h3")
        #expect(placementReport.references.contains { $0.role == "refpack" && $0.slot == "lantern" })
        #expect(report.unknownEntries.isEmpty)
    }

    private struct MixedCutSetup {
        let project: ProductionProject
        let scene: PrevisScene
        let edit: SceneEdit
        let cut: SceneCut
    }

    private func makeMixedH3ToLTXCut(at root: URL) async throws -> MixedCutSetup {
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Mixed Cut")
        let h3Shot = try #require(scene.shots.first)
        var ltxShot = h3Shot
        ltxShot.id = "ltx-followup"
        ltxShot.name = "LTX Reverse"
        ltxShot.setRenderModel(.ltx25)
        var droppedShot = h3Shot
        droppedShot.id = "dropped-shot"
        droppedShot.name = "Dropped"
        scene.shots.append(contentsOf: [ltxShot, droppedShot])
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )
        project = try ProductionProject.open(at: root)

        let hubOrigin = HubArtifactOrigin(
            kind: .model, repo: "artist/nora-h3", commit: String(repeating: "a", count: 40),
            path: "nora.safetensors", sha256: String(repeating: "1", count: 64)
        )
        var h3Adapter = TakeInput(
            role: "adapter", slot: "nora", sourceID: "nora",
            digest: String(repeating: "1", count: 64), retainedPath: "inputs/a/nora.safetensors"
        )
        h3Adapter.checkpointVerified = true
        h3Adapter.hubSources = [hubOrigin]
        let h3RefPack = TakeInput(
            role: "refpack", slot: "lantern", sourceID: "lantern",
            digest: String(repeating: "2", count: 64), retainedPath: "inputs/b/lantern.safetensors"
        )
        let h3Take = try await deliverProvenanceTake(
            in: project, sceneID: scene.id, shotID: h3Shot.id, model: .h3, frames: 9,
            prompt: "H3 wide angle", inputs: [h3Adapter, h3RefPack]
        )
        let keyFromH3 = TakeInput(
            role: H3CockpitGraph.Branch.startFrame.rawValue,
            slot: H3CockpitGraph.Branch.startFrame.rawValue,
            sourceID: "\(scene.id)/\(h3Shot.id)/\(h3Take.id.uuidString)",
            digest: String(repeating: "3", count: 64),
            retainedPath: "inputs/c/start.png"
        )
        let ltxBase = try await deliverProvenanceTake(
            in: project, sceneID: scene.id, shotID: ltxShot.id, model: .ltx25, frames: 9,
            prompt: "LTX reverse angle", inputs: [keyFromH3]
        )
        let ltxRepaired = try await deliverProvenanceTake(
            in: project, sceneID: scene.id, shotID: ltxShot.id, model: .ltx25, frames: 9,
            prompt: "LTX repaired", origin: "repair", parentTakeID: ltxBase.id, inputs: []
        )
        let chosen = try await project.prepareChoice(
            sceneID: scene.id, shotID: ltxShot.id, takeID: ltxRepaired.id
        )
        try project.commitChoice(chosen)
        let baseEdit = try project.edit(for: scene.id)
        let activePlacement = SceneEdit.Placement(
            placementID: UUID(), shotID: ltxShot.id, inFrame: 1, outFrameExclusive: 8
        )
        try project.updatePlacements(for: scene.id, edit: baseEdit, placements: [activePlacement])
        let edit = try project.edit(for: scene.id)
        let cut = try await project.resolveCut(scene: scene, edit: edit)
        return MixedCutSetup(project: project, scene: scene, edit: edit, cut: cut)
    }

    @Test func missingAncestorsMissingTakesAndUnverifiableMediaStayMarkedUnknown() async throws {
        let root = temporaryTestDirectory("f48-unknown-lineage")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Unknowns")
        let shot1 = try #require(scene.shots.first)
        var shot2 = shot1
        shot2.id = "shot-missing-take"
        shot2.name = "Missing Receipt"
        scene.shots.append(shot2)
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )
        project = try ProductionProject.open(at: root)

        let unverifiedClip = TakeInput(
            role: "start_frame",
            slot: "/Users/private/secret/unverified_clip.png",
            sourceID: nil,
            digest: String(repeating: "d", count: 64),
            retainedPath: "inputs/d/unverified_clip.png"
        )
        let unverifiedAdapter = TakeInput(
            role: "adapter",
            slot: "mystery_lora",
            sourceID: nil,
            digest: String(repeating: "e", count: 64),
            retainedPath: "inputs/e/mystery.safetensors"
        )
        let orphanChild = try await deliverProvenanceTake(
            in: project, sceneID: scene.id, shotID: shot1.id, model: .ltx25, frames: 9,
            prompt: "Orphan repair", origin: "repair", parentTakeID: UUID(),
            inputs: [unverifiedClip, unverifiedAdapter]
        )
        let chosen = try await project.prepareChoice(sceneID: scene.id, shotID: shot1.id, takeID: orphanChild.id)
        try project.commitChoice(chosen)

        var edit = try project.edit(for: scene.id)
        edit.chosenTakeByShot[shot2.id] = UUID().uuidString
        edit.placements = [
            SceneEdit.Placement(placementID: UUID(), shotID: shot1.id),
            SceneEdit.Placement(placementID: UUID(), shotID: shot2.id),
        ]
        try AtomicFile.write(JSONEncoder().encode(edit), to: project.editURL(for: scene.id))

        let report = project.deliveryProvenance(scene: scene, edit: edit)
        let categories = Set(report.unknownEntries.map(\.category))
        #expect(categories == [.missingAncestor, .unverifiableMedia, .unverifiedAdapter, .missingTake])
        #expect(report.placements.count == 2)
        #expect(report.placements[1].engineName == "Unknown")

        // Private path in slot must be sanitized to basename in serialized JSON.
        let json = try #require(String(bytes: report.encodedJSON(), encoding: .utf8))
        #expect(!json.contains("/Users/private/secret"))
        #expect(json.contains("unverified_clip.png"))
    }

    private func deliverProvenanceTake(
        in project: ProductionProject,
        sceneID: String,
        shotID: String,
        model: ShotRenderModel,
        frames: Int,
        prompt: String,
        origin: String = "render",
        parentTakeID: UUID? = nil,
        extraControls: JSONObject = [:],
        inputs: [TakeInput]
    ) async throws -> TakeRecord {
        var graph: JSONObject = model == .ltx25
            ? ["prompt": .object(["inputs": .object(extraControls)])]
            : ["41": .object(["inputs": .object([
                "unet_name": .string(inputs.contains { $0.role == "refpack" }
                    ? ShotPlan.referenceCheckpoint
                    : "minimax_h3_fl2va_pruned_bf16.safetensors"),
            ])])]
        if !extraControls.isEmpty, model == .h3 {
            graph["35"] = .object(["inputs": .object(extraControls)])
        }
        var request = TakeRequest(
            recipeID: .clip,
            seed: 42,
            expectedFrameCount: frames,
            graph: graph,
            branches: [.manualPrompts],
            routes: [],
            guideFrames: [0, frames - 1],
            beats: [TakeBeat(text: prompt, frameCount: frames)],
            reviewedPrompt: prompt
        )
        request.renderModel = model
        var take = TakeRecord(
            takeID: UUID(), shotID: shotID, sceneRevision: 0, request: request, inputs: inputs
        )
        take.origin = origin
        take.parentTakeID = parentTakeID
        let folder = try project.takeFolder(sceneID: sceneID, shotID: shotID, id: take.id)
        let outputs = folder.appendingPathComponent("outputs", isDirectory: true)
        try FileManager.default.createDirectory(at: outputs, withIntermediateDirectories: true)
        let movie = outputs.appendingPathComponent("take.mov")
        try ProductionMovieFixture.copyNumbered(first: 0, frames: frames, to: movie)
        let media = try await TakeMedia.measure(movie)
        let bytes = try Data(contentsOf: movie)
        let digest = try RunArtifacts.sha256(of: movie)
        let relative = "scenes/\(sceneID)/shots/\(shotID)/takes/\(take.id.uuidString)/outputs/take.mov"
        take.execution.state = .done
        take.outputs = [TakeOutput(
            server: CockpitComfyMovie(filename: "take.mov", subfolder: "", type: "output"),
            role: .playable,
            relativePath: relative,
            format: "mov",
            byteCount: bytes.count,
            digest: digest,
            downloadedAt: Date(),
            media: media
        )]
        try project.saveTake(take, sceneID: sceneID)
        return take
    }
}
