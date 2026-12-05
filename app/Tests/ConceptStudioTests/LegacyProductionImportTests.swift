import ConceptCore
@testable import ConceptStudio
import CryptoKit
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@Suite("Explicit copies from adapter folders")
struct LegacyProductionImportTests {
    @Test func copiesCollidingPlanningAndReferenceMaterialOnceWithoutSourceAccess() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("adapter")
        let destination = root.appendingPathComponent("production")
        _ = try StudioProject.create(at: source)
        var production = try ProductionProject.create(at: destination)
        try production.storeAsset(production.newAsset(name: "Mara", role: .character))
        let existingScene = try production.createScene(named: "Already here")
        var scene = ShotsSamples.twoPersonWalk().scenes[0]
        scene.id = existingScene.id
        scene.entities[0].referenceAssetSlug = "mara"
        scene.shots[0].referenceAssetSlugs = ["mara"]
        scene.plates = [LocationPlate(
            id: "floor",
            name: "Floor",
            file: "floor.png",
            size: PixelSize(width: 1280, height: 720),
            guides: .none
        )]
        scene.shots[0].plateID = "floor"
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: ShotsDocumentFile.url(in: source)
        )
        let reference = Data("approved build".utf8)
        try writeReference(reference, in: source)
        try AtomicFile.write(
            text: "original plate",
            to: PlateImages.folder(inProject: source).appendingPathComponent("floor.png")
        )
        let oldPlate = PlateImages.folder(inProject: destination).appendingPathComponent("floor.png")
        try AtomicFile.write(text: "existing plate", to: oldPlate)
        let media = [
            "renders/cockpit/movie.mp4",
            "renders/cockpit/movie-2.mov",
            ".conceptstudio/cockpit/controls.json",
            ".conceptstudio/cockpit/latest.json",
            ".conceptstudio/cockpit/preset.json",
            ".conceptstudio/reference-assets/audio/voice.wav",
            ".conceptstudio/reference-assets/bundles/saved.references.safetensors",
        ]
        for path in media {
            try AtomicFile.write(text: path, to: source.appendingPathComponent(path))
        }
        let preview = try LegacyProductionImport.inspect(source: source, destination: destination)
        #expect(preview.warnings.contains { $0.contains("separate filename") })
        let archive = try preview.copy(.init())
        let repeatedArchive = try preview.copy(.init())
        #expect(repeatedArchive == archive)
        let newlyDelivered = source.appendingPathComponent("renders/cockpit/movie-3.mov")
        try Data("collected later".utf8).write(to: newlyDelivered)
        let later = try preview.copy(.init())
        #expect(later != archive)
        #expect(try LegacyImportMap.read(in: later).scenes == LegacyImportMap.read(in: archive).scenes)
        try FileManager.default.moveItem(at: source, to: root.appendingPathComponent("unavailable"))
        let copied = try ProductionProject.open(at: destination)
        #expect(copied.assets.count == 2)
        let imported = try #require(copied.scenes.first(where: { $0.id != existingScene.id }))
        #expect(copied.scenes.count == 2)
        #expect(imported.shots[0].plateID == "floor")
        let plateFile = try #require(imported.plates.first?.file)
        #expect(try String(contentsOf: oldPlate, encoding: .utf8) == "existing plate")
        #expect(try String(
            contentsOf: PlateImages.folder(inProject: destination).appendingPathComponent(plateFile),
            encoding: .utf8
        ) == "original plate")
        let slug = try #require(imported.entities.first?.referenceAssetSlug)
        #expect(slug != "mara")
        #expect(imported.shots[0].referenceAssetSlugs == [slug])
        let built = try #require(ProjectReferenceLibrary.records(in: destination).first(where: { $0.slug == slug }))
        let artifact = try #require(built.artifactURL(for: .refpackVisual))
        #expect(try Data(contentsOf: artifact) == reference)
        for path in media {
            #expect(try String(contentsOf: archive.appendingPathComponent("original/\(path)"), encoding: .utf8) == path)
        }
        #expect(try copied.edit(for: imported.id).chosenTakeByShot.isEmpty)
    }

    @Test func aMalformedPlanningFileIsPreservedWithoutRecoveryWritesToTheAdapter() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("dest")
        _ = try StudioProject.create(at: source)
        _ = try ProductionProject.create(at: destination)
        let bytes = Data("truncated JSON".utf8)
        try AtomicFile.write(bytes, to: ShotsDocumentFile.url(in: source))
        let preview = try LegacyProductionImport.inspect(source: source, destination: destination)
        #expect(preview.warnings.contains { $0.contains("could not be read") })
        let archive = try preview.copy(.init())
        #expect(try Data(contentsOf: ShotsDocumentFile.url(in: source)) == bytes)
        #expect(try Data(contentsOf: ShotsDocumentFile.url(in: archive.appendingPathComponent("original"))) == bytes)
        #expect(try ProductionProject.open(at: destination).scenes.isEmpty)
    }

    @Test func unusableBlockingIsReportedAndRetainedWithoutPublishingAnUneditableScene() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("dest")
        _ = try StudioProject.create(at: source)
        _ = try ProductionProject.create(at: destination)
        var document = ShotsSamples.twoPersonWalk()
        document.scenes[0].shots[0].blockingTakeID = "missing-blocking"
        try ShotsDocumentFile.save(document, to: ShotsDocumentFile.url(in: source))
        let preview = try LegacyProductionImport.inspect(source: source, destination: destination)
        let archive = try preview.copy(.init())
        #expect(try ProductionProject.open(at: destination).scenes.isEmpty)
        #expect(try LegacyImportMap.read(in: archive).problems.contains { $0.contains(document.scenes[0].name) })
        let original = ShotsDocumentFile.url(in: archive.appendingPathComponent("original"))
        #expect(try ShotsDocumentFile.load(from: original).document == document)
    }

    @Test func failedBuildValidationPublishesNoSceneAndRetryCompletes() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("dest")
        _ = try StudioProject.create(at: source)
        _ = try ProductionProject.create(at: destination)
        let scene = ShotsSamples.twoPersonWalk()
        try ShotsDocumentFile.save(scene, to: ShotsDocumentFile.url(in: source))
        let bytes = Data("sample".utf8)
        try writeReference(bytes, in: source)
        let file = ReferenceAssetPaths.rootFolder(in: source).appendingPathComponent("mara/build/ref.safetensors")
        try Data("broken".utf8).write(to: file)
        let preview = try LegacyProductionImport.inspect(source: source, destination: destination)
        #expect(throws: (any Error).self) { try preview.copy(.init()) }
        #expect(try ProductionProject.open(at: destination).scenes.isEmpty)
        #expect(try ShotsDocumentFile.load(from: ShotsDocumentFile.url(in: source)).document == scene)
        try bytes.write(to: file)
        _ = try preview.copy(.init())
        #expect(try ProductionProject.open(at: destination).scenes.map(\.name) == scene.scenes.map(\.name))
    }

    private func writeReference(_ bytes: Data, in source: URL) throws {
        let folder = ReferenceAssetPaths.rootFolder(in: source).appendingPathComponent("mara/build")
        try AtomicFile.write(bytes, to: folder.appendingPathComponent("ref.safetensors"))
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let receipt = ShotsMedia.ReferenceAssetReceipt(
            slug: "mara",
            name: "Mara",
            role: .character,
            artifacts: [.init(
                kind: .refpackVisual,
                path: "ref.safetensors",
                sizeBytes: bytes.count,
                sha256: hash
            )]
        )
        try AtomicFile.write(JSONEncoder().encode(receipt), to: folder.appendingPathComponent("receipt.json"))
    }
}
