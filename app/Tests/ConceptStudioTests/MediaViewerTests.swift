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
