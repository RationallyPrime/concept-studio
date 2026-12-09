import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@Suite("Shots saved-project export integration")
@MainActor
struct ShotsExportIntegrationTests {
    @Test(arguments: [SetPiece.Kind.curvedWall, .crenellatedWall])
    func libraryWallEditsSurviveReopeningAndExport(kind: SetPiece.Kind) async throws {
        let directory = temporaryTestDirectory("Shots-wall")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = ShotsDocumentFile.url(in: directory)
        let catalog = try ContentCatalog.bundled()
        let store = ShotsStore(catalog: catalog, document: ShotsSamples.twoPersonWalk(small: true), saveURL: url)
        let assetID = "set.\(kind.rawValue)"
        #expect(store.libraryAssets(matching: "wall").contains { $0.id == assetID })
        let id = try store.addLibraryAsset(assetID)
        var edited = try #require(store.currentScene?.entities.first { $0.id == id }?.setPiece)
        edited.size = Vec3(6, 4, 0.75)
        edited.inPlate = true
        if kind == .curvedWall { edited.wallSweep = .pi / 3 }
        try store.perform(.setSetPiece(id, edited))
        try store.flush()
        let loaded = try ShotsDocumentFile.load(from: url)
        #expect(!loaded.readOnly && loaded.notice == nil)
        let reopened = ShotsStore(catalog: catalog, document: loaded.document, saveURL: url)
        #expect(reopened.currentScene?.entities.first { $0.id == id }?.setPiece == edited)
        let wall = try #require(reopened.frame?.entities.first { $0.id == id })
        #expect(wall.isInPlate && !wall.isActor && wall.parts.count > 1)
        let snapshot = try reopened.exportSnapshot()
        // A device-backed run exercises all four passes. A headless run still exports the evaluated shot.
        let options = ShotFrameRenderer.isAvailable ? ExportOptions.standard : ExportOptions(passes: [])
        let package = try await ShotExporter(catalog: catalog).export(
            scene: snapshot.scene, shotID: snapshot.shotID, options: options,
            to: FolderDestination(parent: directory), progress: { _ in }
        )
        #expect(Set(package.manifest.passes) == options.passes)
        struct Description: Decodable { let scene: PrevisScene }
        let bytes = try Data(contentsOf: package.url.appendingPathComponent("shot.json"))
        let exported = try JSONDecoder().decode(Description.self, from: bytes)
        #expect(exported.scene.entities.first { $0.id == id }?.setPiece == edited)
    }

    @Test(.enabled(if: ShotFrameRenderer.isAvailable))
    func editedProjectReopensAndExportsAValidTwentyTwoFramePackage() async throws {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let directory = temporaryTestDirectory("Shots-IT3")
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try StudioProject.create(at: directory)
        let session = makeTestSession(preferences: defaults.defaults)
        session.openProject(url: directory)
        await session.task?.value
        let store = try #require(session.shots)
        let notes = try store.importBlockoutProject(ShotsSamples.blockoutProjectJSON())
        let shotID = try #require(store.currentShotID)
        try store.perform(.renameShot(shotID, name: "IT3 saved shot"))
        try store.perform(.setFrameCount(shotID, 22))
        try store.perform(.setCanvas(shotID, ShotCanvas(width: 320, height: 576)))
        try store.perform(.setGuideFrames(shotID, [11]))
        let expected = store.document
        let expectedNotes = try BlockoutImport.document(
            fromProjectJSON: ShotsSamples.blockoutProjectJSON(), catalog: store.catalog
        ).notes
        #expect(notes == expectedNotes)

        #expect(await session.releaseProject())
        session.openProject(url: directory)
        await session.task?.value
        let reopened = try #require(session.shots)
        #expect(reopened.document == expected)
        let snapshot = try reopened.exportSnapshot()
        let destination = directory.appendingPathComponent("Shots", isDirectory: true)
        let exporter = try ShotExporter(catalog: reopened.catalog)
        var progress: [ExportProgress] = []
        let package = try await exporter.export(
            scene: snapshot.scene, shotID: snapshot.shotID, options: .standard,
            to: FolderDestination(parent: destination)
        ) { progress.append($0) }

        #expect(package.url.path.hasPrefix(destination.path + "/"))
        #expect(package.manifest.frameCount == 22)
        #expect(package.manifest.canvas == ShotCanvas(width: 320, height: 576))
        #expect(package.manifest.shot.id == shotID)
        #expect(package.manifest.shot.sceneRevision == snapshot.scene.revision)
        #expect(!progress.isEmpty)
        #expect(progress.last?.fractionCompleted == 1)
        let problems = await PackageValidator.problems(at: package.url)
        #expect(problems.isEmpty, "Invalid exported package: \(problems)")
        #expect(await session.releaseProject())
    }
}
