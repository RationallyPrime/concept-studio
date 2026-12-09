@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@Suite("Production folders and adapter grants")
@MainActor
struct ProductionFolderTests {
    @Test func createAndReopenThroughAnExistingRecentGrant() throws {
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let project = try ProductionProject.create(at: directory, name: "Night exterior")
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let recents = RecentProjects(preferences: defaults.defaults)
        try recents.remember(directory)
        let reopened = try ProductionProject.open(at: recents.restore(directory.path))
        #expect(reopened.id == project.id)
        #expect(reopened.name == "Night exterior")
        #expect(reopened.scenes.isEmpty)
        #expect(throws: StudioError.self) { try ProductionProject.create(at: directory) }
        #expect(try ProductionProject.open(at: directory).id == project.id)
    }

    @Test func anExistingAdapterOrUnrelatedFolderCannotBecomeAProduction() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let noteURL = root.appendingPathComponent("notes.txt")
        let original = Data("Keep my notes".utf8)
        try original.write(to: noteURL)
        #expect(throws: StudioError.self) { try ProductionProject.create(at: root) }
        #expect(try Data(contentsOf: noteURL) == original)
        let adapter = root.appendingPathComponent("adapter")
        let dataset = try StudioProject.create(at: adapter)
        let job = try Data(contentsOf: dataset.jobURL)
        #expect(try ProjectFolderKind.identify(at: adapter) == .adapter)
        #expect(throws: StudioError.self) { try ProductionProject.create(at: adapter) }
        let productionURL = ProjectFolderKind.production.recordURL(in: adapter)
        #expect(!FileManager.default.fileExists(atPath: productionURL.path))
        try Data("conflict".utf8).write(to: productionURL)
        #expect(throws: StudioError.self) { try ProjectFolderKind.identify(at: adapter) }
        #expect(throws: StudioError.self) { try ProductionProject.open(at: adapter) }
        #expect(try Data(contentsOf: dataset.jobURL) == job)
    }

    @Test func blockingAndEditMembershipBelongToEachSceneAfterReopen() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var production = try ProductionProject.create(at: root)
        let cast = production.newAsset(name: "Mara", role: .character)
        try production.storeAsset(cast)
        let exterior = try production.createScene(named: "Street")
        let interior = try production.createScene(named: "Studio")
        #expect(exterior.id != interior.id)
        let catalog = try ContentCatalog.bundled()
        for (scene, heading) in [(exterior, 1.0), (interior, 2.0)] {
            let url = production.shotsURL(for: scene.id)
            let store = try ShotsStore(
                catalog: catalog,
                document: ShotsDocumentFile.load(from: url).document,
                saveURL: url
            )
            var actor = ShotsSamples.twoPersonWalk().scenes[0].entities[0]
            actor.referenceAssetSlug = cast.slug
            actor.placement.heading = heading
            try store.perform(.addEntity(scene.id, actor))
            try store.flush()
        }
        let sourceShot = try #require(exterior.shots.first)
        let edit = SceneEdit(placements: [.init(placementID: UUID(), shotID: sourceShot.id)])
        let editURL = production.shotsURL(for: exterior.id).deletingLastPathComponent()
            .appendingPathComponent("scene.json")
        try JSONEncoder().encode(edit).write(to: editURL, options: .atomic)
        let interrupted = root.appendingPathComponent("scenes/.unfinished")
        try FileManager.default.createDirectory(at: interrupted, withIntermediateDirectories: false)
        try Data("partial".utf8).write(to: interrupted.appendingPathComponent("shots.json"))

        let reopened = try ProductionProject.open(at: root)
        #expect(reopened.scenes.map(\.name) == ["Street", "Studio"])
        #expect(reopened.scenes.map { $0.entities.first?.placement.heading } == [1, 2])
        #expect(reopened.assets.first?.id == cast.id)
        #expect(reopened.scenes.allSatisfy { cast.usedShots(in: $0).map(\.id) == $0.shots.map(\.id) })
        #expect(try reopened.edit(for: exterior.id).placements.map(\.shotID) == [sourceShot.id])
        #expect(try reopened.edit(for: interior.id).placements.isEmpty)
    }

    @Test func movingRelinkingAndSameNamedFoldersKeepLibraryIdentitiesDistinct() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let libraryURL = root.appendingPathComponent("support/adapters.json")
        let library = AdapterLibrary(fileURL: libraryURL)
        let west = root.appendingPathComponent("West/Hero")
        let east = root.appendingPathComponent("East/Hero")
        _ = try StudioProject.create(at: west)
        _ = try StudioProject.create(at: east)
        let first = try library.register(west)
        let second = try library.register(east)
        #expect(first.id != second.id)
        try library.saveStep(.review, for: first.id)
        let moved = root.appendingPathComponent("Renamed")
        try FileManager.default.moveItem(at: west, to: moved)
        _ = try StudioProject.create(at: west)
        let replacement = try library.register(west)
        #expect(replacement.id != first.id)
        #expect(throws: StudioError.self) { try library.relink(first.id, to: west) }
        try library.relink(first.id, to: moved)
        let reopened = AdapterLibrary(fileURL: libraryURL)
        try reopened.load()
        #expect(reopened.entries.count == 3)
        #expect(reopened.entries.first(where: { $0.id == first.id })?.lastStep == .review)
        #expect(try reopened.resolve(first.id).resolvingSymlinksInPath().path == moved.resolvingSymlinksInPath().path)
        #expect(try reopened.resolve(second.id).resolvingSymlinksInPath().path == east.resolvingSymlinksInPath().path)
    }
}
