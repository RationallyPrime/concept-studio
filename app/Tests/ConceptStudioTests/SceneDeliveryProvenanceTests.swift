import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
@testable import ShotsMedia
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
            revisions: ["Lightricks/LTX-2.5": "ltx-pin-001"],
            inputs: []
        )
        let removedH3Take = try await deliverProvenanceTake(
            in: project, sceneID: scene.id, shotID: removedShot.id, model: .h3, frames: 9,
            prompt: "Removed H3 shot", revisions: ["Comfy-Org/MiniMax-H3": "h3-unused"], inputs: []
        )
        let keptChoice = try await project.prepareChoice(sceneID: scene.id, shotID: keptShot.id, takeID: ltxTake.id)
        try project.commitChoice(keptChoice)
        let removedChoice = try await project.prepareChoice(
            sceneID: scene.id, shotID: removedShot.id, takeID: removedH3Take.id
        )
        try project.commitChoice(removedChoice)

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
        #expect(report.enginesUsed[0].modelRevisions == [
            .init(repo: "Lightricks/LTX-2.5", revision: "ltx-pin-001", variant: "Distilled · Text to video"),
        ])
        #expect(!report.enginesUsed[0].hasUnrecordedRevision)
        #expect(report.enginesUsed.first?.licenseID == "ltx-2.x-community-license-agreement")
        #expect(report.unknownEntries.isEmpty)
        #expect(report.placements.count == 1)
        #expect(report.placements[0].inFrame == 2 && report.placements[0].outFrameExclusive == 7)
        #expect(report.placements[0].outputDigest == ltxTake.completedMovie?.digest)

        let receiptURL = try project.saveLocalDeliveryProvenanceReceipt(
            report, sceneID: scene.id, exportedStem: "Pure LTX"
        )
        let rawText = try String(contentsOf: receiptURL, encoding: .utf8)
        #expect(!rawText.contains(root.path) && !rawText.contains("f48-pure-ltx-secret-folder"))
        #expect(!rawText.contains("SECRET_PROMPT_DO_NOT_LEAK") && !rawText.contains("hf_secret_token_999"))
        #expect(!rawText.contains("reviewedPrompt") && !rawText.contains("retainedPath"))
    }

    @Test func mixedCutPreservesMultiVariantRevisionsInternalRepairArtifactsOriginalReceiptAndCleanExport(
    ) async throws {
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
        let h3Engine = try #require(report.enginesUsed.first { $0.id == ShotRenderModel.h3.rawValue })
        #expect(h3Engine.modelRevisions.map(\.revision).sorted() == ["h3-fl2va-rev", "h3-ref2va-rev"])
        #expect(report.unknownEntries.isEmpty)
        let placementReport = try #require(report.placements.first)
        #expect(placementReport.references.contains { $0.provenanceNote == "Picture generation (Sunburst)" })
        #expect(placementReport.references.contains { $0.provenanceNote == "Parent take movie" })
        #expect(placementReport.references.contains { $0.provenanceNote == "Repair region mask" })
        #expect(placementReport.ancestors.contains { $0.engineID == ShotRenderModel.h3.rawValue })
    }

    @Test func staleOrDisabledFinishesAndDialogueRepairDoNotFabricateEngineOrApplyFinishedDigest() async throws {
        let root = temporaryTestDirectory("f48-finishes-dialogue")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Finish Checks")
        let dialogueShot = try #require(scene.shots.first)
        var finishShot = dialogueShot
        finishShot.id = "finish-shot"; finishShot.name = "Finished Shot"
        scene.shots.append(finishShot)
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )
        project = try ProductionProject.open(at: root)

        let dialogueTake = try await deliverDialogueRepairTake(in: project, sceneID: scene.id, shotID: dialogueShot.id)
        try await project.commitChoice(project.prepareChoice(
            sceneID: scene.id, shotID: dialogueShot.id, takeID: dialogueTake.id
        ))
        let finishSource = try await deliverProvenanceTake(
            in: project, sceneID: scene.id, shotID: finishShot.id, model: .ltx25, frames: 9,
            prompt: "LTX finish source", revisions: ["Lightricks/LTX-2.5": "ltx-pin-002"], inputs: []
        )
        try await project.commitChoice(project.prepareChoice(
            sceneID: scene.id, shotID: finishShot.id, takeID: finishSource.id
        ))

        let dialoguePlacement = SceneEdit.Placement(placementID: UUID(), shotID: dialogueShot.id)
        let finishPlacementID = UUID()
        var finishPlacement = SceneEdit.Placement(
            placementID: finishPlacementID, shotID: finishShot.id, inFrame: 1, outFrameExclusive: 5
        )
        finishPlacement.finishOverride = .operation(.interpolate)
        try project.updatePlacements(
            for: scene.id, edit: project.edit(for: scene.id), placements: [dialoguePlacement, finishPlacement]
        )
        let finishedRecord = try await deliverPlacementFinish(
            in: project, sceneID: scene.id, shotID: finishShot.id,
            placementID: finishPlacementID, sourceTake: finishSource, trim: 1 ..< 5, settings: .interpolate
        )

        // 1. Active matching finish + dialogue repair: neither fabricates H3; finish digest is reported.
        let activeEdit = try project.edit(for: scene.id)
        let activeReport = try await project.deliveryProvenance(
            scene: scene, edit: activeEdit, cut: project.resolveCut(scene: scene, edit: activeEdit)
        )
        #expect(activeReport.enginesUsed.map(\.id) == [ShotRenderModel.ltx25.rawValue])
        #expect(activeReport.placements[0].engineName == "Audio repair")
        #expect(activeReport.placements[1].finishOperations == [SceneFinish.Settings.interpolate.title])
        #expect(activeReport.placements[1].outputDigest == finishedRecord.completedMovie?.digest)

        // 2. Trimmed placement makes the 1..<5 finish stale: falls back to source digest & empty finishOps.
        var trimmed = finishPlacement
        trimmed.inFrame = 2; trimmed.outFrameExclusive = 6
        try project.updatePlacements(for: scene.id, edit: activeEdit, placements: [dialoguePlacement, trimmed])
        let staleEdit = try project.edit(for: scene.id)
        let staleReport = try await project.deliveryProvenance(
            scene: scene, edit: staleEdit, cut: project.resolveCut(scene: scene, edit: staleEdit)
        )
        #expect(staleReport.placements[1].finishOperations.isEmpty)
        #expect(staleReport.placements[1].outputDigest == finishSource.completedMovie?.digest)

        // 3. Explicitly disabled finish (.source bypass) on 1..<5: must NOT report the finish.
        var disabled = finishPlacement; disabled.finishOverride = .source
        var disabledEdit = staleEdit
        disabledEdit.sceneFinish = .interpolate
        disabledEdit.placements = [dialoguePlacement, disabled]
        try project.saveEdit(disabledEdit, replacing: staleEdit, for: scene.id)
        let disabledReport = try await project.deliveryProvenance(
            scene: scene, edit: disabledEdit, cut: project.resolveCut(scene: scene, edit: disabledEdit)
        )
        #expect(disabledReport.placements[1].finishOperations.isEmpty)
        #expect(disabledReport.placements[1].outputDigest == finishSource.completedMovie?.digest)
    }

    @Test func refPackTracesOnlyContributingBuildExcerptsAndIgnoresLaterUnrelatedExcerpts() async throws {
        let root = temporaryTestDirectory("f48-refpack-excerpts")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Excerpts")
        let ltxShot = try #require(scene.shots.first)
        var h3Shot = ltxShot
        h3Shot.id = "h3-consumer"; h3Shot.name = "H3 Consumer"
        var unrelatedShot = ltxShot
        unrelatedShot.id = "ltx-later"; unrelatedShot.name = "Unrelated Later"
        scene.shots.append(contentsOf: [h3Shot, unrelatedShot])
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )
        project = try ProductionProject.open(at: root)

        let contributingLTX = try await deliverProvenanceTake(
            in: project, sceneID: scene.id, shotID: ltxShot.id, model: .ltx25, frames: 9,
            prompt: "Contributing LTX", revisions: ["Lightricks/LTX-2.5": "ltx-pin-a"], inputs: []
        )
        let unrelatedLTX = try await deliverProvenanceTake(
            in: project, sceneID: scene.id, shotID: unrelatedShot.id, model: .ltx25, frames: 9,
            prompt: "Unrelated later LTX", revisions: ["Lightricks/LTX-2.5": "ltx-pin-b"], inputs: []
        )

        var asset = project.newAsset(name: "Nora", role: .character)
        let usedRel = "assets/\(asset.slug)/used.png"
        let laterRel = "assets/\(asset.slug)/later.png"
        let usedURL = root.appendingPathComponent(usedRel), laterURL = root.appendingPathComponent(laterRel)
        try FileManager.default.createDirectory(
            at: usedURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("used-excerpt-bytes".utf8).write(to: usedURL)
        try Data("later-excerpt-bytes".utf8).write(to: laterURL)
        let usedDigest = try RunArtifacts.sha256(of: usedURL)
        asset.pictures = try [
            ProductionPicture(id: UUID(), name: "used.png", original: usedRel, excerpt: TakeExcerpt(
                kind: .still, sceneID: scene.id, shotID: ltxShot.id, takeID: contributingLTX.id,
                movieSHA256: #require(contributingLTX.completedMovie?.digest),
                firstFrame: 0, lastFrame: 0, startSeconds: 0, endSeconds: 0
            )),
            ProductionPicture(id: UUID(), name: "later.png", original: laterRel, excerpt: TakeExcerpt(
                kind: .still, sceneID: scene.id, shotID: unrelatedShot.id, takeID: unrelatedLTX.id,
                movieSHA256: #require(unrelatedLTX.completedMovie?.digest),
                firstFrame: 0, lastFrame: 0, startSeconds: 0, endSeconds: 0
            )),
        ]
        try project.storeAsset(asset)

        let buildDir = try writeRefPackBuild(
            for: asset, sourceFileName: "used.png", sourceDigest: usedDigest, in: root
        )
        let packDigest = try RunArtifacts
            .sha256(of: buildDir.appendingPathComponent("refpack/\(asset.slug).safetensors"))
        let refPackInput = TakeInput(
            role: "refpack", slot: asset.slug, sourceID: "\(asset.id)/\(buildDir.lastPathComponent)",
            digest: packDigest, retainedPath: "inputs/r/pack.safetensors"
        )
        let h3Consumer = try await deliverProvenanceTake(
            in: project, sceneID: scene.id, shotID: h3Shot.id, model: .h3, frames: 9,
            prompt: "H3 using RefPack", revisions: ["Comfy-Org/MiniMax-H3": "h3-ref2va-rev"],
            inputs: [refPackInput]
        )
        let choice = try await project.prepareChoice(sceneID: scene.id, shotID: h3Shot.id, takeID: h3Consumer.id)
        try project.commitChoice(choice)
        let baseEdit = try project.edit(for: scene.id)
        try project.updatePlacements(
            for: scene.id, edit: baseEdit,
            placements: [SceneEdit.Placement(placementID: UUID(), shotID: h3Shot.id)]
        )
        let edit = try project.edit(for: scene.id)
        let cut = try await project.resolveCut(scene: scene, edit: edit)
        let report = project.deliveryProvenance(scene: scene, edit: edit, cut: cut)
        let ancestorIDs = Set(report.placements[0].ancestors.map(\.id))
        #expect(ancestorIDs.contains(contributingLTX.id))
        #expect(!ancestorIDs.contains(unrelatedLTX.id))
        #expect(report.unknownEntries.isEmpty)
    }

    @Test func missingAncestorsUnrecordedRevisionsAndUnverifiableMediaStayMarkedUnknown() async throws {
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
            role: "start_frame", slot: "/Users/private/secret/unverified_clip.png", sourceID: nil,
            digest: String(repeating: "d", count: 64), retainedPath: "inputs/d/unverified_clip.png"
        )
        let unverifiedAdapter = TakeInput(
            role: "adapter", slot: "mystery_lora", sourceID: nil,
            digest: String(repeating: "e", count: 64), retainedPath: "inputs/e/mystery.safetensors"
        )
        // revisions: nil proves unrecorded execution revision is flagged unknown rather than fabricated from ModelTable.
        let orphanChild = try await deliverProvenanceTake(
            in: project, sceneID: scene.id, shotID: shot1.id, model: .ltx25, frames: 9,
            prompt: "Orphan repair", origin: "repair", parentTakeID: UUID(),
            revisions: nil, inputs: [unverifiedClip, unverifiedAdapter]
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

        let cut = try await project.resolveCut(scene: scene, edit: edit)
        let report = project.deliveryProvenance(scene: scene, edit: edit, cut: cut)
        let categories = Set(report.unknownEntries.map(\.category))
        #expect(categories == [
            .missingAncestor, .unverifiableMedia, .unverifiedAdapter, .missingTake, .unrecordedModelRevision,
        ])
        #expect(report.enginesUsed[0].modelRevisions.isEmpty)
        #expect(report.enginesUsed[0].hasUnrecordedRevision)
        #expect(report.placements[1].engineName == "Unknown" && report.placements[1].outputDigest == nil)

        let json = try #require(String(bytes: report.encodedJSON(), encoding: .utf8))
        #expect(!json.contains("/Users/private/secret") && json.contains("unverified_clip.png"))
    }
}

private extension SceneEditResolutionTests {
    struct MixedCutSetup {
        let project: ProductionProject
        let scene: PrevisScene
        let edit: SceneEdit
        let cut: SceneCut
    }

    func makeMixedH3ToLTXCut(at root: URL) async throws -> MixedCutSetup {
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Mixed Cut")
        let h3RefShot = try #require(scene.shots.first)
        var h3FLShot = h3RefShot
        h3FLShot.id = "h3-fl"
        h3FLShot.name = "H3 FL"
        var ltxShot = h3RefShot
        ltxShot.id = "ltx-followup"
        ltxShot.name = "LTX Reverse"
        ltxShot.setRenderModel(.ltx25)
        scene.shots.append(contentsOf: [h3FLShot, ltxShot])
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )
        project = try ProductionProject.open(at: root)

        let h3RefTake = try await deliverProvenanceTake(
            in: project, sceneID: scene.id, shotID: h3RefShot.id, model: .h3, frames: 9,
            prompt: "H3 Ref2VA", revisions: ["Comfy-Org/MiniMax-H3": "h3-ref2va-rev"],
            inputs: [TakeInput(
                role: "refpack", slot: "lantern", sourceID: nil,
                digest: String(repeating: "2", count: 64), retainedPath: "inputs/b/lantern.safetensors"
            )]
        )
        let keyFromRef = TakeInput(
            role: H3CockpitGraph.Branch.startFrame.rawValue, slot: "startFrame",
            sourceID: "\(scene.id)/\(h3RefShot.id)/\(h3RefTake.id.uuidString)",
            digest: String(repeating: "3", count: 64), retainedPath: "inputs/c/start.png"
        )
        let h3FLTake = try await deliverProvenanceTake(
            in: project, sceneID: scene.id, shotID: h3FLShot.id, model: .h3, frames: 9,
            prompt: "H3 FL2VA", revisions: ["Comfy-Org/MiniMax-H3": "h3-fl2va-rev"], inputs: [keyFromRef]
        )

        let framedPic = try makeReencodedFramePicture(in: root)
        let keyFromFL = TakeInput(
            role: H3CockpitGraph.Branch.startFrame.rawValue, slot: "startFrame",
            sourceID: "\(scene.id)/\(h3FLShot.id)/\(h3FLTake.id.uuidString)",
            digest: String(repeating: "4", count: 64), retainedPath: "inputs/d/start2.png"
        )
        let ltxBase = try await deliverProvenanceTake(
            in: project, sceneID: scene.id, shotID: ltxShot.id, model: .ltx25, frames: 9,
            prompt: "LTX reverse", revisions: ["Lightricks/LTX-2.5": "ltx-pin-mix"],
            inputs: [keyFromFL, framedPic]
        )
        let ltxMovie = try #require(ltxBase.completedMovie)
        var ltxRegionRepair = try await deliverProvenanceTake(
            in: project, sceneID: scene.id, shotID: ltxShot.id, model: .ltx25, frames: 9,
            prompt: "Region repair", origin: "repair", parentTakeID: ltxBase.id,
            revisions: ["Lightricks/LTX-2.5": "ltx-pin-mix"],
            inputs: [
                TakeInput(
                    role: "source", slot: "Parent movie", sourceID: ltxBase.id.uuidString,
                    digest: ltxMovie.digest, retainedPath: ltxMovie.relativePath
                ),
                TakeInput(
                    role: "mask", slot: "Repair mask", sourceID: nil,
                    digest: String(repeating: "5", count: 64), retainedPath: "inputs/m/mask.png"
                ),
            ]
        )
        let ltxMedia = try #require(ltxMovie.media)
        ltxRegionRepair.repair = try TakeRepair(
            operation: .region, frames: 0 ..< 9, output: ltxMovie, change: "Fix hand",
            region: RepairRegion(
                sourceWidth: ltxMedia.width, sourceHeight: ltxMedia.height, x: 0, y: 0, width: 32, height: 32
            )
        )
        try project.saveTake(ltxRegionRepair, sceneID: scene.id)
        let chosen = try await project.prepareChoice(sceneID: scene.id, shotID: ltxShot.id, takeID: ltxRegionRepair.id)
        try project.commitChoice(chosen)

        let baseEdit = try project.edit(for: scene.id)
        let active = SceneEdit.Placement(placementID: UUID(), shotID: ltxShot.id, inFrame: 1, outFrameExclusive: 8)
        try project.updatePlacements(for: scene.id, edit: baseEdit, placements: [active])
        let edit = try project.edit(for: scene.id)
        let cut = try await project.resolveCut(scene: scene, edit: edit)
        return MixedCutSetup(project: project, scene: scene, edit: edit, cut: cut)
    }

    func makeReencodedFramePicture(in root: URL) throws -> TakeInput {
        let origPicRel = "inputs/origpic/key.png"
        let origPicURL = root.appendingPathComponent(origPicRel)
        try FileManager.default.createDirectory(
            at: origPicURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("orig-picture".utf8).write(to: origPicURL)
        try writeSunburstReceipt(beside: origPicURL)
        let fittedRel = "inputs/fittedpic/start.png"
        let fittedURL = root.appendingPathComponent(fittedRel)
        try FileManager.default.createDirectory(
            at: fittedURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("fitted-picture".utf8).write(to: fittedURL)
        return try TakeInput(
            role: H3CockpitGraph.Branch.endFrame.rawValue, slot: "endFrame", sourceID: origPicRel,
            digest: RunArtifacts.sha256(of: fittedURL), retainedPath: fittedRel
        )
    }

    func writeRefPackBuild(
        for asset: ProductionAsset, sourceFileName: String, sourceDigest: String, in root: URL
    ) throws -> URL {
        let buildDir = ReferenceAssetCatalog.folder(inProject: root)
            .appendingPathComponent("builds/\(asset.slug)-20261216", isDirectory: true)
        let packRel = "refpack/\(asset.slug).safetensors"
        let packURL = buildDir.appendingPathComponent(packRel)
        try FileManager.default.createDirectory(
            at: packURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let packBytes = Data("synthetic-refpack".utf8)
        try packBytes.write(to: packURL)
        let receipt = try ReferenceAssetReceipt(
            slug: asset.slug, name: asset.name, role: .character, conceptType: "identity",
            sources: [.init(filename: sourceFileName, kind: .image, sha256: sourceDigest)],
            artifacts: [.init(
                kind: .refpackVisual, path: packRel, format: "bexplains.refpack", target: "h3",
                entryCount: 1, entryKinds: [.image], tokens: 128,
                sizeBytes: packBytes.count, sha256: RunArtifacts.sha256(of: packURL)
            )],
            createdAt: "2026-12-16T00:00:00Z"
        )
        try JSONEncoder().encode(receipt).write(to: buildDir.appendingPathComponent("receipt.json"))
        return buildDir
    }

    func writeSunburstReceipt(beside url: URL) throws {
        let json = """
        {"recipe":{"model":"gpt-image-2.6-sunburst","shape":"1:1","quality":"medium",
        "resolution":"1K","transparent":false,"prompt":"secret"},
        "inputs":[],"width":512,"height":512,"seconds":1.0,"usage":{},"created":0}
        """
        let receipt = try JSONDecoder().decode(PictureReceipt.self, from: Data(json.utf8))
        try receipt.write(beside: url)
    }

    func deliverPlacementFinish(
        in project: ProductionProject,
        sceneID: String,
        shotID: String,
        placementID: UUID,
        sourceTake: TakeRecord,
        trim: Range<Int>,
        settings: SceneFinish.Settings
    ) async throws -> TakeRecord {
        let sourceOutput = try #require(sourceTake.playableOutput)
        let sourceMedia = try #require(sourceOutput.media)
        let finish = SceneFinish(
            placementID: placementID, sourceTakeID: sourceTake.id, sourceDigest: sourceOutput.digest,
            trim: trim, settings: settings, media: sourceMedia
        )
        var record = TakeRecord(
            takeID: UUID(), shotID: shotID, sceneRevision: 0, request: sourceTake.request, inputs: []
        )
        record.request.renderModel = nil
        record.finish = finish
        let folder = try project.finishFolder(sceneID: sceneID, id: record.id)
        let outputs = folder.appendingPathComponent("outputs", isDirectory: true)
        try FileManager.default.createDirectory(at: outputs, withIntermediateDirectories: true)
        let movie = outputs.appendingPathComponent("finished.mov")
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Production/finished-1-5-48fps.mov")
        try FileManager.default.copyItem(at: fixture, to: movie)
        let media = try await TakeMedia.measure(movie)
        let bytes = try Data(contentsOf: movie)
        let digest = try RunArtifacts.sha256(of: movie)
        record.execution.state = .done
        record.outputs = [TakeOutput(
            server: CockpitComfyMovie(filename: "finished.mov", subfolder: "", type: "output"),
            role: .playable,
            relativePath: "scenes/\(sceneID)/finishes/\(record.id.uuidString)/outputs/finished.mov",
            format: "mov", byteCount: bytes.count, digest: digest, downloadedAt: Date(), media: media
        )]
        try project.saveTake(record, sceneID: sceneID)
        return record
    }

    func deliverProvenanceTake(
        in project: ProductionProject,
        sceneID: String,
        shotID: String,
        model: ShotRenderModel,
        frames: Int,
        prompt: String,
        origin: String = "render",
        parentTakeID: UUID? = nil,
        extraControls: JSONObject = [:],
        dialogue: Bool = false,
        revisions: [String: String]?,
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
            recipeID: .clip, seed: 42, expectedFrameCount: frames, graph: graph,
            branches: [.manualPrompts], routes: [], guideFrames: [0, frames - 1],
            beats: [TakeBeat(text: prompt, frameCount: frames)], reviewedPrompt: prompt
        )
        request.renderModel = model
        var take = TakeRecord(
            takeID: UUID(), shotID: shotID, sceneRevision: 0, request: request, inputs: inputs
        )
        take.origin = origin
        take.parentTakeID = parentTakeID
        take.execution.modelRevisions = revisions
        let folder = try project.takeFolder(sceneID: sceneID, shotID: shotID, id: take.id)
        let outputs = folder.appendingPathComponent("outputs", isDirectory: true)
        try FileManager.default.createDirectory(at: outputs, withIntermediateDirectories: true)
        let movie = outputs.appendingPathComponent("take.mov")
        if dialogue {
            let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appending(path: "Fixtures/Production/dialogue-\(frames).mov")
            try FileManager.default.copyItem(at: source, to: movie)
        } else {
            try ProductionMovieFixture.copyNumbered(first: 0, frames: frames, to: movie)
        }
        let media = try await TakeMedia.measure(movie)
        let bytes = try Data(contentsOf: movie)
        let digest = try RunArtifacts.sha256(of: movie)
        take.execution.state = .done
        take.outputs = [TakeOutput(
            server: CockpitComfyMovie(filename: "take.mov", subfolder: "", type: "output"),
            role: .playable,
            relativePath: "scenes/\(sceneID)/shots/\(shotID)/takes/\(take.id.uuidString)/outputs/take.mov",
            format: "mov", byteCount: bytes.count, digest: digest, downloadedAt: Date(), media: media
        )]
        try project.saveTake(take, sceneID: sceneID)
        return take
    }

    func deliverDialogueRepairTake(
        in project: ProductionProject, sceneID: String, shotID: String
    ) async throws -> TakeRecord {
        let parent = try await deliverProvenanceTake(
            in: project, sceneID: sceneID, shotID: shotID, model: .ltx25, frames: 9,
            prompt: "LTX dialogue clip", dialogue: true, revisions: ["Lightricks/LTX-2.5": "ltx-pin-002"], inputs: []
        )
        let movie = try #require(parent.completedMovie)
        let src = TakeInput(
            role: "source",
            slot: "Parent",
            sourceID: parent.id.uuidString,
            digest: movie.digest,
            retainedPath: movie.relativePath
        )
        var repair = try await deliverProvenanceTake(
            in: project, sceneID: sceneID, shotID: shotID, model: .h3, frames: 9,
            prompt: "Dialogue swap", origin: "repair", parentTakeID: parent.id,
            dialogue: true, revisions: nil, inputs: [src]
        )
        repair.request.renderModel = nil
        repair.repair = try TakeRepair(
            operation: .dialogue,
            frames: 0 ..< 9,
            output: movie,
            change: "Komdu inn.",
            region: nil
        )
        try project.saveTake(repair, sceneID: sceneID)
        return repair
    }
}
