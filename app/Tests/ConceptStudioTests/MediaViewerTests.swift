@testable import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing
import UniformTypeIdentifiers

@Suite("full-size media viewer")
@MainActor
struct MediaViewerTests {
    @Test func navigationKeepsOrderAndStopsAtEnds() throws {
        let first = MediaViewerItem.project("first.jpg")
        let second = MediaViewerItem.project("second.mp4")
        var selection = try #require(MediaViewerSelection(item: first, items: [first, second]))
        selection.move(-1)
        #expect(selection.item == first)
        selection.move(1)
        #expect(selection.item == second)
        selection.move(1)
        #expect(selection.index == 1)
        selection.move(-1)
        #expect(selection.item == first)
        #expect(MediaViewerSelection(item: first, items: []) == nil)
    }

    @Test func metadataReadsOriginalImageDimensionsAndFileSize() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = try MediaFixtures.encoded(MediaFixtures.image(width: 1024, height: 768), type: .png)
        let url = folder.appendingPathComponent("original.png")
        try data.write(to: url)
        let info = try await MediaViewerFileInfo.read(url)
        #expect(info.width == 1024)
        #expect(info.height == 768)
        #expect(info.bytes == data.count)
    }

    @Test func metadataReadsClipDimensions() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("clip.mp4")
        try await MediaFixtures.video(at: url, width: 80, height: 64)
        let info = try await MediaViewerFileInfo.read(url)
        #expect(info.width == 80)
        #expect(info.height == 64)
        #expect(info.bytes > 0)
    }

    @Test func importSourceSurvivesReopenAndOldMediaStateLoads() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sourceFolder = folder.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        let source = sourceFolder.appendingPathComponent("source.png")
        try MediaFixtures.encoded(MediaFixtures.image(), type: .png).write(to: source)
        let target = folder.appendingPathComponent("project")
        var project = try StudioProject.create(at: target)
        try await project.importFiles([source])
        let id = try #require(project.images.first?.id)
        let reopened = try await StudioProject.open(at: target)
        #expect(reopened.mediaState.origins[id] == "Folder · source.png")
        let oldState = try JSONDecoder().decode(ProjectMediaState.self, from: Data("{}".utf8))
        #expect(oldState.origins.isEmpty)
    }

    @Test func excludedCaptionEditsWriteBesideExcludedFileAndReopen() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "MediaViewerTests." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        var project = try StudioProject.create(at: folder)
        let id = try project.importData(MediaFixtures.encoded(MediaFixtures.image(), type: .png), name: "sample.png")
        try project.setIncluded(id, false)
        let session = makeTestSession(preferences: preferences)
        session.project = project
        session.saveCaption(id: id, text: "Caption edited while excluded.", final: false)
        await session.editTask?.value
        #expect(session.errorMessage == nil)
        #expect(session.project?.excludedImages.first?.caption == "Caption edited while excluded.")
        #expect(!FileManager.default
            .fileExists(atPath: project.imagesDirectory.appendingPathComponent("sample.txt").path))
        let reopened = try await StudioProject.open(at: folder)
        #expect(reopened.excludedImages.first?.caption == "Caption edited while excluded.")
    }

    @Test func importPreservesPictureReceiptAcrossNormalizationCollisionAndLeavesPlainFilesAlone() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sourceFolder = folder.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)

        let editedHEIC = sourceFolder.appendingPathComponent("edited.heic")
        try Data(contentsOf: MediaFixtures.datedHEIC).write(to: editedHEIC)
        let originalReceipt = try makeReceipt(
            model: "gpt-image-2.6-flare",
            inputs: [("base.png", "aaa111"), ("wardrobe.png", "bbb222")],
            requestID: "req-42",
            estimatedUSD: 0.08,
            staging: .init(last: true, digest: "stage-abc")
        )
        try originalReceipt.write(beside: editedHEIC)
        try Data("Edited studio portrait".utf8).write(to: sourceFolder.appendingPathComponent("edited.txt"))

        let plainPNG = sourceFolder.appendingPathComponent("plain.png")
        try MediaFixtures.encoded(MediaFixtures.image(width: 64, height: 64), type: .png).write(to: plainPNG)

        let clip = sourceFolder.appendingPathComponent("clip.mp4")
        try await MediaFixtures.video(at: clip, width: 64, height: 64)
        try originalReceipt.write(beside: clip)

        let projectDir = folder.appendingPathComponent("project")
        var project = try StudioProject.create(at: projectDir)
        try await project.importFiles([editedHEIC, plainPNG, clip])

        let importedEdited = try #require(project.images.first { $0.id == "edited.png" })
        #expect(importedEdited.caption == "Edited studio portrait")
        let keptReceipt = try #require(PictureReceipt.read(importedEdited.url))
        #expect(keptReceipt.recipe == originalReceipt.recipe)
        #expect(keptReceipt.inputs.map(\.name) == ["base.png", "wardrobe.png"])
        #expect(keptReceipt.inputs.map(\.sha256) == ["aaa111", "bbb222"])
        #expect(keptReceipt.requestID == "req-42")
        #expect(keptReceipt.estimatedUSD == 0.08)
        #expect(keptReceipt.staging == .init(last: true, digest: "stage-abc"))
        #expect(keptReceipt.created == originalReceipt.created)

        let importedPlain = try #require(project.images.first { $0.id == "plain.png" })
        #expect(PictureReceipt.read(importedPlain.url) == nil)
        #expect(!FileManager.default.fileExists(atPath: PictureReceipt.sidecar(importedPlain.url).path))

        let importedClip = try #require(project.images.first { $0.id == "clip.mp4" })
        #expect(PictureReceipt.read(importedClip.url) == nil)

        // Collision rename preserves the receipt beside the renamed file.
        try await project.importFiles([editedHEIC])
        let renamedEdited = try #require(project.images.first { $0.id == "edited-2.png" })
        #expect(PictureReceipt.read(renamedEdited.url)?.requestID == "req-42")
        #expect(PictureReceipt.read(importedEdited.url)?.requestID == "req-42")

        // An orphaned .ai.json in imagesDirectory reserves its stem so a plain file cannot inherit it.
        let orphanReceiptTarget = project.imagesDirectory.appendingPathComponent("orphan.png")
        try originalReceipt.write(beside: orphanReceiptTarget)
        let orphanSource = sourceFolder.appendingPathComponent("orphan.png")
        try MediaFixtures.encoded(MediaFixtures.image(width: 64, height: 64), type: .png).write(to: orphanSource)
        try await project.importFiles([orphanSource])
        let importedOrphan = try #require(project.images.first { $0.id.hasPrefix("orphan") })
        #expect(importedOrphan.id == "orphan-2.png")
        #expect(PictureReceipt.read(importedOrphan.url) == nil)
    }

    @Test func failedImportRollsBackCopiedPictureReceipt() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sourceFolder = folder.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)

        let broken = sourceFolder.appendingPathComponent("broken.png")
        try MediaFixtures.encoded(MediaFixtures.image(width: 64, height: 64), type: .png).write(to: broken)
        try makeReceipt(model: "gpt-image-2.6-sunburst").write(beside: broken)
        try Data("not valid json".utf8).write(to: sourceFolder.appendingPathComponent("broken.json"))

        var project = try StudioProject.create(at: folder.appendingPathComponent("project"))
        await #expect(throws: Error.self) {
            try await project.importFiles([broken])
        }
        let target = project.imagesDirectory.appendingPathComponent("broken.png")
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(!FileManager.default.fileExists(atPath: PictureReceipt.sidecar(target).path))
    }

    @Test func aiNamedMediaKeepsOrdinaryCaptionRecordAndOwnPictureReceipt() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let png = try MediaFixtures.encoded(MediaFixtures.image(width: 64, height: 64), type: .png)
        let source = folder.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)

        // Plain .ai-named file with an ordinary caption ResponseRecord (no PictureReceipt).
        let plainAI = source.appendingPathComponent("portrait.ai.png")
        try png.write(to: plainAI)
        let plainRecord = ResponseRecord(
            sampleID: "portrait.ai.png", status: .written, skill: "default", profile: "still",
            captioner: ModelNames(requested: "test"), critic: nil,
            caption: Caption(caption: "Portrait with .ai in its filename", usable: true, note: nil)
        )
        try AtomicFile.write(
            plainRecord.jsonValue.pythonDumpsData(),
            to: source.appendingPathComponent("portrait.ai.json")
        )

        // .ai-named file carrying BOTH an ordinary ResponseRecord and its own genuine PictureReceipt.
        let editedAI = source.appendingPathComponent("studio.ai.png")
        try png.write(to: editedAI)
        let editedRecord = ResponseRecord(
            sampleID: "studio.ai.png", status: .written, skill: "default", profile: "still",
            captioner: ModelNames(requested: "test"), critic: nil,
            caption: Caption(caption: "Edited .ai-named still", usable: true, note: nil)
        )
        try AtomicFile.write(
            editedRecord.jsonValue.pythonDumpsData(),
            to: source.appendingPathComponent("studio.ai.json")
        )
        try makeReceipt(model: "gpt-image-2.6-sunburst", requestID: "req-studio").write(beside: editedAI)

        var project = try StudioProject.create(at: folder.appendingPathComponent("project"))
        try await project.importFiles([plainAI, editedAI])

        let importedPlain = try #require(project.images.first { $0.id == "portrait.ai.png" })
        #expect(importedPlain.caption == "Portrait with .ai in its filename")
        #expect(PictureReceipt.read(importedPlain.url) == nil)

        let importedEdited = try #require(project.images.first { $0.id == "studio.ai.png" })
        #expect(importedEdited.caption == "Edited .ai-named still")
        #expect(PictureReceipt.read(importedEdited.url)?.requestID == "req-studio")
    }

    @Test func receiptStemCollisionsPreserveOriginalBytesInBothDirectionsAndOnRollback() async throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let png = try MediaFixtures.encoded(MediaFixtures.image(width: 64, height: 64), type: .png)
        let jpg = try MediaFixtures.encoded(MediaFixtures.image(width: 64, height: 64), type: .jpeg)

        // 1. rose.png + rose.png.ai.json retained; importing rose.png.ai.jpg (success and failing rollback)
        // must rename rose.png.ai.jpg and preserve rose.png.ai.json bytes exactly.
        let sourceRose = folder.appendingPathComponent("source-rose")
        try FileManager.default.createDirectory(at: sourceRose, withIntermediateDirectories: true)
        let rose = sourceRose.appendingPathComponent("rose.png")
        try png.write(to: rose)
        try makeReceipt(model: "gpt-image-2.6-flare", requestID: "req-rose").write(beside: rose)

        var project = try StudioProject.create(at: folder.appendingPathComponent("project"))
        try await project.importFiles([rose])
        let retainedReceiptURL = try PictureReceipt.sidecar(#require(project.images.first { $0.id == "rose.png" }).url)
        let originalReceiptBytes = try Data(contentsOf: retainedReceiptURL)

        let sourceColliding = folder.appendingPathComponent("source-colliding")
        try FileManager.default.createDirectory(at: sourceColliding, withIntermediateDirectories: true)
        let colliding = sourceColliding.appendingPathComponent("rose.png.ai.jpg")
        try jpg.write(to: colliding)
        try Data("Colliding caption".utf8).write(to: sourceColliding.appendingPathComponent("rose.png.ai.txt"))
        try await project.importFiles([colliding])
        let importedColliding = try #require(project.images.first { $0.id.hasPrefix("rose.png.ai-") })
        #expect(importedColliding.id == "rose.png.ai-2.jpg")
        #expect(importedColliding.caption == "Colliding caption")
        #expect(try Data(contentsOf: retainedReceiptURL) == originalReceiptBytes)

        let sourceFailing = folder.appendingPathComponent("source-failing")
        try FileManager.default.createDirectory(at: sourceFailing, withIntermediateDirectories: true)
        let failingColliding = sourceFailing.appendingPathComponent("rose.png.ai.jpg")
        try jpg.write(to: failingColliding)
        try Data("corrupt json".utf8).write(to: sourceFailing.appendingPathComponent("rose.png.ai.json"))
        await #expect(throws: Error.self) { try await project.importFiles([failingColliding]) }
        #expect(try Data(contentsOf: retainedReceiptURL) == originalReceiptBytes)

        // 2. Reverse order: rose.png.ai.jpg + rose.png.ai.json ResponseRecord already in project,
        // then importing rose.png + rose.png.ai.json PictureReceipt renames rose.png and preserves record bytes.
        var reverseProject = try StudioProject.create(at: folder.appendingPathComponent("reverse-project"))
        let sourceNamed = folder.appendingPathComponent("source-named")
        try FileManager.default.createDirectory(at: sourceNamed, withIntermediateDirectories: true)
        let existingNamed = sourceNamed.appendingPathComponent("rose.png.ai.jpg")
        try jpg.write(to: existingNamed)
        let namedRecord = ResponseRecord(
            sampleID: "rose.png.ai.jpg", status: .written, skill: "default", profile: "still",
            captioner: ModelNames(requested: "test"), critic: nil,
            caption: Caption(caption: "Record for rose.png.ai.jpg", usable: true, note: nil)
        )
        try AtomicFile.write(
            namedRecord.jsonValue.pythonDumpsData(),
            to: sourceNamed.appendingPathComponent("rose.png.ai.json")
        )
        try await reverseProject.importFiles([existingNamed])
        let retainedRecordURL = reverseProject.imagesDirectory.appendingPathComponent("rose.png.ai.json")
        let retainedRecordBytes = try Data(contentsOf: retainedRecordURL)
        #expect(reverseProject.images.first?.caption == "Record for rose.png.ai.jpg")

        try await reverseProject.importFiles([rose])
        let renamedRose = try #require(reverseProject.images.first { $0.id == "rose-2.png" })
        #expect(PictureReceipt.read(renamedRose.url)?.requestID == "req-rose")
        #expect(try Data(contentsOf: retainedRecordURL) == retainedRecordBytes)
    }

    @Test func viewerSourceSummarySurfacesPictureReceiptForKeptAndImportedPictures() throws {
        let folder = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        var project = try StudioProject.create(at: folder)

        let generatedReceipt = try makeReceipt(model: "gpt-image-2.6-sunburst")
        let png = try MediaFixtures.encoded(MediaFixtures.image(width: 64, height: 64), type: .png)
        let keptID = try project.keepTrainingPicture(GeneratedPicture(png: png, receipt: generatedReceipt))
        let keptImage = try #require(project.images.first { $0.id == keptID })
        let keptSummary = MediaViewerSourceSummary(
            origin: project.mediaState.origins[keptID],
            receipt: PictureReceipt.read(keptImage.url),
            hasUpscale: false
        )
        #expect(keptSummary.receiptLine == "Source: Generated with AI · \(PictureModel.sunburst.title)")
        #expect(keptSummary.receiptDetail == nil)
        #expect(keptSummary.importOrigin == nil)
        #expect(keptSummary.missingOriginNote == nil)

        let editedReceipt = try makeReceipt(
            model: "gpt-image-2.6-flare",
            inputs: [("base.png", "aaa"), ("outfit.png", "bbb")]
        )
        let importedEdited = MediaViewerSourceSummary(
            origin: "Folder · edited.jpg", receipt: editedReceipt, hasUpscale: false
        )
        #expect(importedEdited.receiptLine == "Source: Edited with AI · \(PictureModel.flare.title)")
        #expect(importedEdited.receiptDetail == "Source pictures: base.png, outfit.png")
        #expect(importedEdited.importOrigin == "Folder · edited.jpg")
        #expect(importedEdited.missingOriginNote == nil)

        let plainImported = MediaViewerSourceSummary(
            origin: "Folder · source.png", receipt: nil, hasUpscale: false
        )
        #expect(plainImported.receiptLine == nil)
        #expect(plainImported.importOrigin == "Folder · source.png")
        #expect(plainImported.missingOriginNote == nil)

        let unrecorded = MediaViewerSourceSummary(origin: nil, receipt: nil, hasUpscale: false)
        #expect(unrecorded.receiptLine == nil)
        #expect(unrecorded.missingOriginNote == "Original import source was not recorded.")
    }

    private func makeReceipt(
        model: String,
        inputs: [(String, String)] = [],
        requestID: String? = nil,
        estimatedUSD: Double? = nil,
        staging: PictureReceipt.Staging? = nil
    ) throws -> PictureReceipt {
        let inputJSON = inputs.map { "{\"name\":\"\($0.0)\",\"sha256\":\"\($0.1)\"}" }.joined(separator: ",")
        let reqField = requestID.map { ",\"requestID\":\"\($0)\"" } ?? ""
        let usdField = estimatedUSD.map { ",\"estimatedUSD\":\($0)" } ?? ""
        let json = """
        {"recipe":{"model":"\(model)","shape":"1:1","quality":"medium","resolution":"1K",
        "transparent":false,"prompt":"Studio portrait"},"inputs":[\(inputJSON)],
        "width":64,"height":64,"seconds":1.2,"usage":{"output_tokens":100},"created":1700000000
        \(reqField)\(usdField)}
        """
        var receipt = try JSONDecoder().decode(PictureReceipt.self, from: Data(json.utf8))
        receipt.staging = staging
        return receipt
    }

    private func temporaryDirectory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaViewerTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}
