import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI
import Testing

/// The Cast step's row, with a button that takes the coat off its wearer while the row is on screen.
private struct SheetRowHost: View {
    let fixture: ReferenceSheetFixture
    @State var plan: ShotPlan

    var body: some View {
        ShotReferenceSheetStatusRow(
            project: fixture.project, scene: fixture.scene, shot: fixture.shot, plan: plan, isReadOnly: false
        )
        Button("Change wearer") {
            plan.assignOutfit(fixture.coat.slug, to: fixture.bram.slug, assets: fixture.project.assets)
        }
    }
}

extension ShotPlanTests {
    @MainActor @Test func theCastRowAsksForFreshApprovalWhenTheWearerChangesOnScreen() async throws {
        let root = temporaryTestDirectory("reference-sheet-row")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try ReferenceSheetFixture.makeTwoPeopleOutfitAndPlate(at: root)
        let draft = fixture.project.suggestedReferenceSheetDraft(
            scene: fixture.scene, shot: fixture.shot, plan: fixture.plan
        )
        _ = try fixture.project.approveReferenceSheet(
            scene: fixture.scene, shot: fixture.shot, plan: fixture.plan, draft: draft
        )
        let row = ShotControls(content: SheetRowHost(fixture: fixture, plan: fixture.plan))
        defer { row.close() }
        try await row.requireText("Approved · 4 panels · 768×448")
        try await row.press("Change wearer")
        try await row.requireText("Needs fresh approval (1 issue)")
    }

    @Test func composesReordersApprovesAndReopensReferenceSheetWithSamePixelsWearersAndDigests() throws {
        let root = temporaryTestDirectory("f07-reference-sheet-roundtrip")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try ReferenceSheetFixture.makeTwoPeopleOutfitAndPlate(at: root)

        // Snapshot an existing H3 RefPack bundle to prove F07 leaves H3 bundles untouched.
        let h3Build = try ProjectReferenceLibrary.writableRoot(in: root)
            .appendingPathComponent(fixture.nora.slug).appendingPathComponent("build-1")
        try FileManager.default.createDirectory(at: h3Build, withIntermediateDirectories: true)
        let h3Weights = Data([9, 8, 7, 6])
        let h3Receipt = try JSONEncoder().encode(ShotsMedia.ReferenceAssetReceipt(
            slug: fixture.nora.slug, name: fixture.nora.name, role: .character,
            artifacts: [.init(kind: .refpackVisual, path: "nora.safetensors")]
        ))
        try h3Weights.write(to: h3Build.appendingPathComponent("nora.safetensors"))
        try h3Receipt.write(to: h3Build.appendingPathComponent("receipt.json"))

        var draft = fixture.project.suggestedReferenceSheetDraft(
            scene: fixture.scene, shot: fixture.shot, plan: fixture.plan
        )
        #expect(draft.panels.count == 4)
        #expect(draft.panels[0].priority == .priority && draft.panels[1].priority == .priority)
        #expect(draft.panels[2].priority == .supporting && draft.panels[3].priority == .supporting)

        let initialPreview = try fixture.project.previewReferenceSheet(
            scene: fixture.scene, shot: fixture.shot, plan: fixture.plan, draft: draft
        )
        #expect(initialPreview.pixelSize == PixelSize(width: 768, height: 448))
        #expect(initialPreview.panels[0].areaFraction > initialPreview.panels[2].areaFraction)
        #expect(initialPreview.panels[1].areaFraction > initialPreview.panels[3].areaFraction)
        // Left panel should be Nora's cut (red), NOT her uncut original (magenta).
        let noraSample = try ReferenceSheetFixture.rgbPixel(in: initialPreview.image, x: 128, y: 224)
        #expect(noraSample.r > 230 && noraSample.g < 25 && noraSample.b < 25)
        // Upper right should be Outfit's cut (green), lower right should be Plate (yellow).
        let outfitSample = try ReferenceSheetFixture.rgbPixel(in: initialPreview.image, x: 640, y: 112)
        #expect(outfitSample.r < 25 && outfitSample.g > 200 && outfitSample.b < 25)
        let plateSample = try ReferenceSheetFixture.rgbPixel(in: initialPreview.image, x: 640, y: 336)
        #expect(plateSample.r > 230 && plateSample.g > 220 && plateSample.b < 25)

        // Reorder panels: Bram before Nora, Plate before Outfit, plus a deterministic crop on Bram.
        draft.panels.swapAt(0, 1)
        draft.panels.swapAt(2, 3)
        draft.panels[0].crop = .upperBody

        let approvedSheet = try fixture.project.approveReferenceSheet(
            scene: fixture.scene, shot: fixture.shot, plan: fixture.plan, draft: draft
        )
        let approved = try #require(approvedSheet.approved)
        let sheetURL = try #require(ReferenceAssetPaths.confinedURL(
            relativePath: approved.imagePath, in: root, requireExisting: true
        ))
        let originalPNGBytes = try Data(contentsOf: sheetURL)

        // Reopen project from disk and verify identical pixels, panel map, wearer mapping, and source digests.
        let reopened = try ProductionProject.open(at: root)
        let loaded = try #require(try reopened.referenceSheet(sceneID: fixture.scene.id, shotID: fixture.shot.id))
        let loadedApproved = try #require(loaded.approved)
        #expect(loadedApproved == approved)
        #expect(loadedApproved.panels.map(\.title) == ["Bram", "Nora", "Courtyard", "Lantern Coat"])
        #expect(loadedApproved.panels[0].crop == .upperBody)
        #expect(loadedApproved.wearerMap == [fixture.coat.slug: fixture.nora.slug])
        #expect(loadedApproved.panels.first { $0.title == "Lantern Coat" }?.wearerSlug == fixture.nora.slug)
        let allAssetPanelsUsedCut = loadedApproved.panels.filter { $0.role != .plate }.allSatisfy(\.usedApprovedCut)
        #expect(allAssetPanelsUsedCut)
        #expect(loadedApproved.panels.first { $0.role == .plate }?.usedApprovedCut == false)
        #expect(loadedApproved.sourceDigests.count == 4)
        #expect(reopened.validateApprovedReferenceSheet(
            loadedApproved, scene: fixture.scene, shot: fixture.shot, plan: fixture.plan
        ).isEmpty)

        let reopenedPNGBytes = try Data(contentsOf: sheetURL)
        #expect(reopenedPNGBytes == originalPNGBytes)
        let reopenedImage = try PlateImages.read(sheetURL, name: "Approved sheet")
        // After reorder: left is Bram (blue), center is Nora (red), upper right is Courtyard (yellow), lower right is
        // Coat (green).
        let leftReordered = try ReferenceSheetFixture.rgbPixel(in: reopenedImage, x: 128, y: 224)
        #expect(leftReordered.r < 25 && leftReordered.g < 25 && leftReordered.b > 230)
        let upperRightReordered = try ReferenceSheetFixture.rgbPixel(in: reopenedImage, x: 640, y: 112)
        #expect(upperRightReordered.r > 230 && upperRightReordered.g > 220 && upperRightReordered.b < 25)
        let lowerRightReordered = try ReferenceSheetFixture.rgbPixel(in: reopenedImage, x: 640, y: 336)
        #expect(lowerRightReordered.r < 25 && lowerRightReordered.g > 200 && lowerRightReordered.b < 25)

        // Confirm H3 RefPack bundle was completely untouched.
        #expect(try Data(contentsOf: h3Build.appendingPathComponent("nora.safetensors")) == h3Weights)
        #expect(try Data(contentsOf: h3Build.appendingPathComponent("receipt.json")) == h3Receipt)
    }

    @Test func refusesUncutOriginalsWhenCutRequiredAndAllowsUncutLocations() throws {
        let root = temporaryTestDirectory("f07-uncut-refusal")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Study")
        let shot = scene.shots[0]

        let rawFile = root.appendingPathComponent("raw.png")
        try ReferenceSheetFixture.writeSolidPNG(rgb: (200, 50, 50), size: (64, 64), to: rawFile)

        // These roles require a decision. An explicit original is valid, a missing cut alone is not.
        for role in [ReferenceAssetRole.character, .subject, .outfit, .item] {
            let asset = project.newAsset(name: "Uncut \(role.rawValue)", role: role)
            try project.storeAsset(asset)
            try project.addPictures([rawFile], cuts: [:], to: asset.id)
            let stored = try #require(project.assets.first { $0.id == asset.id })
            let picture = try #require(stored.pictures.first)
            let draft = ShotReferenceSheet.Draft(panels: [
                .init(source: .assetPicture(assetSlug: stored.slug, pictureID: picture.id), priority: .priority),
            ])
            let plan = ShotPlan(routes: [ShotRoute(slug: stored.slug, method: .textOnly)])
            #expect(throws: StudioError.self) {
                _ = try project.previewReferenceSheet(scene: scene, shot: shot, plan: plan, draft: draft)
            }
            #expect(throws: StudioError.self) {
                _ = try project.approveReferenceSheet(scene: scene, shot: shot, plan: plan, draft: draft)
            }
            try project.replaceCut(nil, for: picture.id, in: stored.id)
            let sheet = try project.approveReferenceSheet(scene: scene, shot: shot, plan: plan, draft: draft)
            let approved = try #require(sheet.approved)
            #expect(approved.panels.first?.usedApprovedCut == false)
            #expect(approved.panels.first?.sourcePath == picture.original)
            let issues = project.validateApprovedReferenceSheet(approved, scene: scene, shot: shot, plan: plan)
            #expect(!issues.contains(.missingApprovedCut(assetName: stored.name, pictureName: picture.name)))
        }

        // Location does not require a white cut and succeeds with its original image.
        let room = project.newAsset(name: "Library", role: .location)
        try project.storeAsset(room)
        try project.addPictures([rawFile], cuts: [:], to: room.id)
        let storedRoom = try #require(project.assets.first { $0.id == room.id })
        let roomPic = try #require(storedRoom.pictures.first)
        let locationDraft = ShotReferenceSheet.Draft(panels: [
            .init(source: .assetPicture(assetSlug: storedRoom.slug, pictureID: roomPic.id), priority: .supporting),
        ])
        let sheet = try project.approveReferenceSheet(
            scene: scene, shot: shot, plan: ShotPlan(), draft: locationDraft
        )
        #expect(sheet.approved?.panels.first?.usedApprovedCut == false)
    }

    @Test func detectsSourceChangesMissingCutsDeletedPlatesWearerDriftAndTamperedSheetWithoutRebuilding() throws {
        let root = temporaryTestDirectory("f07-staleness")
        defer { try? FileManager.default.removeItem(at: root) }
        var fixture = try ReferenceSheetFixture.makeTwoPeopleOutfitAndPlate(at: root)
        let draft = fixture.project.suggestedReferenceSheetDraft(
            scene: fixture.scene, shot: fixture.shot, plan: fixture.plan
        )
        let approvedSheet = try fixture.project.approveReferenceSheet(
            scene: fixture.scene, shot: fixture.shot, plan: fixture.plan, draft: draft
        )
        let approved = try #require(approvedSheet.approved)
        let sheetURL = try #require(ReferenceAssetPaths.confinedURL(
            relativePath: approved.imagePath, in: root, requireExisting: true
        ))
        let originalDigest = approved.imageDigest

        // 1. Modify Nora's cut file on disk -> flags sourceChanged, keeps original approved digest untouched.
        let noraPanel = try #require(approved.panels.first { $0.title == "Nora" })
        let noraCutURL = try #require(ReferenceAssetCatalog.safeRelativeURL(noraPanel.sourcePath, base: root))
        try ReferenceSheetFixture.writeSolidPNG(rgb: (10, 240, 240), size: (64, 64), to: noraCutURL)
        let afterEdit = fixture.project.validateApprovedReferenceSheet(
            approved, scene: fixture.scene, shot: fixture.shot, plan: fixture.plan
        )
        #expect(afterEdit.contains(.sourceChanged(panelTitle: "Nora", path: noraPanel.sourcePath)))
        let stillOriginal = try #require(try fixture.project.referenceSheet(
            sceneID: fixture.scene.id, shotID: fixture.shot.id
        ))
        #expect(stillOriginal.approved?.imageDigest == originalDigest)

        // 2. Remove approvedCut on Bram (leaving original intact) -> flags missingApprovedCut, never substitutes
        // original.
        var bram = try #require(fixture.project.assets.first { $0.id == fixture.bram.id })
        bram.pictures[0].approvedCut = nil
        try fixture.project.storeAsset(bram)
        let afterCutRemoved = fixture.project.validateApprovedReferenceSheet(
            approved, scene: fixture.scene, shot: fixture.shot, plan: fixture.plan
        )
        #expect(afterCutRemoved.contains(.missingApprovedCut(assetName: "Bram", pictureName: bram.pictures[0].name)))

        // 3. Delete the plate file -> flags sourceMissing.
        let plateURL = try PlateImages.url(
            of: fixture.plate, in: PlateImages.folder(inProject: root)
        )
        try FileManager.default.removeItem(at: plateURL)
        let afterPlateDeleted = fixture.project.validateApprovedReferenceSheet(
            approved, scene: fixture.scene, shot: fixture.shot, plan: fixture.plan
        )
        #expect(afterPlateDeleted.contains { issue in
            if case .sourceMissing(panelTitle: "Courtyard", detail: _) = issue { return true }
            return false
        })

        // 4. Reassign outfit wearer from Nora to Bram -> flags wearerChanged.
        var changedPlan = fixture.plan
        changedPlan.assignOutfit(fixture.coat.slug, to: fixture.bram.slug, assets: fixture.project.assets)
        let afterWearerChange = fixture.project.validateApprovedReferenceSheet(
            approved, scene: fixture.scene, shot: fixture.shot, plan: changedPlan
        )
        #expect(afterWearerChange.contains(.wearerChanged(
            outfitName: "Lantern Coat", approvedWearer: fixture.nora.slug, currentWearer: fixture.bram.slug
        )))

        // 5. Tamper with, then delete, the approved sheet file itself -> flags sheetFileModified then sheetFileMissing.
        try Data("corrupted".utf8).write(to: sheetURL)
        let afterTamper = fixture.project.validateApprovedReferenceSheet(
            approved, scene: fixture.scene, shot: fixture.shot, plan: fixture.plan
        )
        #expect(afterTamper.contains(.sheetFileModified(path: approved.imagePath)))
        try FileManager.default.removeItem(at: sheetURL)
        let afterDelete = fixture.project.validateApprovedReferenceSheet(
            approved, scene: fixture.scene, shot: fixture.shot, plan: fixture.plan
        )
        #expect(afterDelete.contains(.sheetFileMissing(path: approved.imagePath)))
    }

    @Test func soloHeroLayoutMatchesL04FiftyPercentLeftPriorityAndSupportingRight() {
        let canvas = PixelSize(width: 768, height: 448)
        let rects = ShotReferenceSheetComposer.layout(
            priorities: [.priority, .supporting, .supporting, .supporting],
            canvas: canvas
        )
        #expect(rects.count == 4)
        let totalArea = Double(canvas.width * canvas.height)
        // Solo priority hero occupies exact 50% on the left (matching L04 Branch B).
        #expect(rects[0] == .init(x: 0, y: 0, width: 384, height: 448))
        #expect(abs(Double(rects[0].width * rects[0].height) / totalArea - 0.5) < 0.001)
        // Supporting wardrobe sits upper right; prop and environment fill the lower right half.
        #expect(rects[1].x == 384 && rects[1].y == 0)
        #expect(rects[2].x >= 384 && rects[2].y > 0)
        #expect(rects[3].x >= 384 && rects[3].y > 0)
        let summedArea = rects.reduce(0) { $0 + $1.width * $1.height }
        #expect(summedArea == canvas.width * canvas.height)
        let heroNorm = ShotReferenceSheet.NormalizedRect(
            x: 0, y: 0, width: 0.5, height: 1
        )
        #expect(ShotReferenceSheetComposer.positionDescription(for: heroNorm, totalPanels: 4) == "left")
    }

    @Test func refusesApprovalWhenSourceChangesAfterPreviewAndPreservesDraftAndCorruptedFiles() throws {
        let root = temporaryTestDirectory("f07-approval-race-and-draft")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try ReferenceSheetFixture.makeTwoPeopleOutfitAndPlate(at: root)
        var draft = fixture.project.suggestedReferenceSheetDraft(
            scene: fixture.scene, shot: fixture.shot, plan: fixture.plan
        )

        // Initial approval establishes a baseline approved snapshot.
        let initialPreview = try fixture.project.previewReferenceSheet(
            scene: fixture.scene, shot: fixture.shot, plan: fixture.plan, draft: draft
        )
        let firstApproved = try fixture.project.approveReferenceSheet(
            scene: fixture.scene, shot: fixture.shot, plan: fixture.plan, draft: draft,
            reviewedPreview: initialPreview
        )

        // Saving unapproved draft edits persists the draft across reopen while leaving approved untouched.
        draft.panels.swapAt(0, 1)
        draft.panels[0].crop = .portraitHead
        let savedDraft = try fixture.project.saveReferenceSheetDraft(
            draft, sceneID: fixture.scene.id, shotID: fixture.shot.id
        )
        #expect(savedDraft.approved == firstApproved.approved)
        let reopenedDraft = try #require(
            try ProductionProject.open(at: root).referenceSheet(sceneID: fixture.scene.id, shotID: fixture.shot.id)
        )
        #expect(reopenedDraft.draft == draft)
        #expect(reopenedDraft.approved == firstApproved.approved)

        // Replace a source file on disk between preview and approve -> MUST refuse drift without saving.
        let reviewed = try fixture.project.previewReferenceSheet(
            scene: fixture.scene, shot: fixture.shot, plan: fixture.plan, draft: draft
        )
        let plateURL = try PlateImages.url(of: fixture.plate, in: PlateImages.folder(inProject: root))
        try ReferenceSheetFixture.writeSolidPNG(rgb: (20, 200, 220), size: (96, 64), to: plateURL)
        #expect(throws: StudioError.self) {
            _ = try fixture.project.approveReferenceSheet(
                scene: fixture.scene, shot: fixture.shot, plan: fixture.plan, draft: draft,
                reviewedPreview: reviewed
            )
        }
        let unchangedAfterRace = try #require(
            try fixture.project.referenceSheet(sceneID: fixture.scene.id, shotID: fixture.shot.id)
        )
        #expect(unchangedAfterRace.approved == firstApproved.approved)

        // Refreshing the preview after the file change succeeds on the next explicit approval.
        let refreshed = try fixture.project.previewReferenceSheet(
            scene: fixture.scene, shot: fixture.shot, plan: fixture.plan, draft: draft
        )
        #expect(refreshed.imageDigest != reviewed.imageDigest)
        let updated = try fixture.project.approveReferenceSheet(
            scene: fixture.scene, shot: fixture.shot, plan: fixture.plan, draft: draft,
            reviewedPreview: refreshed
        )
        #expect(updated.approved?.imageDigest == refreshed.imageDigest)

        // Corrupted or future-version reference-sheet.json must throw and remain untouched on disk.
        let sheetJSON = root
            .appendingPathComponent("scenes/\(fixture.scene.id)/shots/\(fixture.shot.id)/reference-sheet.json")
        let futureBytes = Data(#"{"version":99,"draft":{"panels":[]}}"#.utf8)
        try futureBytes.write(to: sheetJSON)
        #expect(throws: StudioError.self) {
            _ = try fixture.project.referenceSheet(sceneID: fixture.scene.id, shotID: fixture.shot.id)
        }
        #expect(throws: StudioError.self) {
            _ = try fixture.project.saveReferenceSheetDraft(draft, sceneID: fixture.scene.id, shotID: fixture.shot.id)
        }
        #expect(throws: StudioError.self) {
            _ = try fixture.project.approveReferenceSheet(
                scene: fixture.scene, shot: fixture.shot, plan: fixture.plan, draft: draft,
                reviewedPreview: refreshed
            )
        }
        #expect(try Data(contentsOf: sheetJSON) == futureBytes)
    }
}

struct ReferenceSheetFixture {
    var project: ProductionProject
    var scene: PrevisScene
    var shot: Shot
    var plan: ShotPlan
    let nora: ProductionAsset
    let bram: ProductionAsset
    let coat: ProductionAsset
    let plate: LocationPlate

    static func makeTwoPeopleOutfitAndPlate(at root: URL) throws -> Self {
        var project = try ProductionProject.create(at: root)
        let noraAsset = project.newAsset(name: "Nora", role: .character)
        let bramAsset = project.newAsset(name: "Bram", role: .character)
        let coatAsset = project.newAsset(name: "Lantern Coat", role: .outfit)
        try project.storeAsset(noraAsset)
        try project.storeAsset(bramAsset)
        try project.storeAsset(coatAsset)

        let rawMagenta = root.appendingPathComponent("uncut-magenta.png")
        let noraCut = root.appendingPathComponent("nora-cut.png")
        let bramCut = root.appendingPathComponent("bram-cut.png")
        let coatCut = root.appendingPathComponent("coat-cut.png")
        try writeSolidPNG(rgb: (240, 20, 240), size: (64, 64), to: rawMagenta)
        try writeSolidPNG(rgb: (245, 10, 10), size: (64, 64), to: noraCut)
        try writeSolidPNG(rgb: (10, 10, 245), size: (64, 64), to: bramCut)
        try writeSolidPNG(rgb: (10, 220, 10), size: (64, 64), to: coatCut)

        try project.addPictures([rawMagenta], cuts: [rawMagenta: noraCut], to: noraAsset.id)
        try project.addPictures([rawMagenta], cuts: [rawMagenta: bramCut], to: bramAsset.id)
        try project.addPictures([rawMagenta], cuts: [rawMagenta: coatCut], to: coatAsset.id)

        let platesDir = PlateImages.folder(inProject: root)
        try FileManager.default.createDirectory(at: platesDir, withIntermediateDirectories: true)
        let plateFile = "courtyard.png"
        try writeSolidPNG(rgb: (245, 235, 10), size: (96, 64), to: platesDir.appendingPathComponent(plateFile))
        let plate = LocationPlate(
            id: "plate-courtyard",
            name: "Courtyard",
            file: plateFile,
            size: PixelSize(width: 96, height: 64),
            match: nil,
            guides: .none
        )

        var scene = try project.createScene(named: "Lanternfall")
        scene.plates.append(plate)
        scene.shots[0].canvas = ShotCanvas(width: 768, height: 448)
        scene.shots[0].plateID = plate.id
        scene.shots[0].setRenderModel(.ltx25)
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )

        let nora = try #require(project.assets.first { $0.id == noraAsset.id })
        let bram = try #require(project.assets.first { $0.id == bramAsset.id })
        let coat = try #require(project.assets.first { $0.id == coatAsset.id })
        var plan = ShotPlan(routes: [
            ShotRoute(slug: nora.slug, method: .textOnly),
            ShotRoute(slug: bram.slug, method: .textOnly),
            ShotRoute(slug: coat.slug, method: .textOnly),
        ])
        plan.controls[ShotPlan.megapixels.fieldID] = .double(768.0 * 448 / 1_000_000)
        plan.assignOutfit(coat.slug, to: nora.slug, assets: project.assets)
        try project.savePlan(plan, sceneID: scene.id, shotID: scene.shots[0].id)
        return Self(
            project: project, scene: scene, shot: scene.shots[0], plan: plan,
            nora: nora, bram: bram, coat: coat, plate: plate
        )
    }

    static func writeSolidPNG(rgb: (UInt8, UInt8, UInt8), size: (Int, Int), to url: URL) throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: size.0, height: size.1, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(
            red: CGFloat(rgb.0) / 255, green: CGFloat(rgb.1) / 255, blue: CGFloat(rgb.2) / 255, alpha: 1
        )
        context.fill(CGRect(x: 0, y: 0, width: size.0, height: size.1))
        let image = try #require(context.makeImage())
        try StillWriter.writePNG(image, to: url)
    }

    static func rgbPixel(in image: CGImage, x: Int, y: Int) throws -> (r: UInt8, g: UInt8, b: UInt8) {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try #require(CGContext(
            data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let offset = (y * image.width + x) * 4
        return (bytes[offset], bytes[offset + 1], bytes[offset + 2])
    }
}
