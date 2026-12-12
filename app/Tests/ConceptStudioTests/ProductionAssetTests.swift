import AppKit
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

struct ProductionAssetTests {
    @Test func castingOnePersonInTwoScenesKeepsTheirPosesAndShotLinks() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var person = project.newAsset(name: "Nora", role: .character)
        person.adapterID = UUID()
        try project.storeAsset(person)
        for (index, name) in ["Rooftop", "Morning"].enumerated() {
            var scene = try project.createScene(named: name)
            scene.entities.append(PrevisEntity(
                id: "cast",
                assetID: "human",
                name: person.name,
                placement: Placement(
                    position: Vec3(Double(index), 0, 1),
                    heading: 0,
                    scale: 1
                ),
                referenceAssetSlug: person.slug
            ))
            try ShotsDocumentFile.save(
                ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
                to: project.shotsURL(for: scene.id)
            )
        }
        person.name = "Nora Jones"
        try project.storeAsset(person)
        let opened = try ProductionProject.open(at: root)
        let linked = try #require(opened.assets.first)
        #expect(linked.adapterID == person.adapterID)
        #expect(linked.name == "Nora Jones")
        #expect(opened.scenes.map { linked.usedShots(in: $0).map(\.id) } == opened.scenes.map { $0.shots.map(\.id) })
        #expect(Set(opened.scenes.compactMap { $0.entities.first?.placement.position.x }) == [0, 1])
        var uncast = try #require(opened.scenes.first)
        uncast.entities.removeAll()
        uncast.shots.append(.make(id: "detail", name: "Detail", takeID: uncast.blocking[0].id, cameraMarkID: "mark"))
        uncast.shots[1].referenceAssetSlugs = [person.slug]
        #expect(linked.usedShots(in: uncast).map(\.id) == ["detail"])
    }

    @Test func copyRetainsPicturesApprovedCutsAndBuildUnderItsOwnSlug() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var source = try ProductionProject.create(at: root.appendingPathComponent("City Lights"))
        var target = try ProductionProject.create(at: root.appendingPathComponent("Night Walk"))
        let local = target.newAsset(name: "Nora", role: .character)
        try target.storeAsset(local)
        let person = source.newAsset(name: "Nora", role: .character)
        try source.storeAsset(person)
        let picture = root.appendingPathComponent("portrait.png")
        let cut = root.appendingPathComponent("white.png")
        try Data([1, 2]).write(to: picture)
        try Data([3, 4]).write(to: cut)
        try source.addPictures([picture], cuts: [picture: cut], to: person.id)
        var described = try #require(source.assets.first)
        described.description = "A woman with short grey hair."
        described.descriptionByCaptioner = true
        try source.storeAsset(described)
        let receipt = ShotsMedia.ReferenceAssetReceipt(
            slug: person.slug,
            name: person.name,
            role: person.role,
            artifacts: [.init(kind: .refpackVisual, path: "nora.safetensors")]
        )
        let built = try ProjectReferenceLibrary.writableRoot(in: source.directory)
            .appendingPathComponent(person.slug).appendingPathComponent("build-1")
        try FileManager.default.createDirectory(at: built, withIntermediateDirectories: true)
        try Data([5, 6]).write(to: built.appendingPathComponent("nora.safetensors"))
        try JSONEncoder().encode(receipt).write(to: built.appendingPathComponent("receipt.json"))
        let record = try #require(ProjectReferenceLibrary.records(in: source.directory).first)
        let copied = try target.copyAsset(#require(source.assets.first), from: source.directory, build: record)
        try FileManager.default.removeItem(at: source.directory)
        let reopened = try ProductionProject.open(at: target.directory)
        let asset = try #require(reopened.assets.first { $0.id == copied.id })
        #expect(asset.id != person.id)
        #expect(asset.slug != local.slug)
        #expect(asset.description == "A woman with short grey hair." && asset.descriptionByCaptioner == true)
        let saved = try #require(asset.pictures.first)
        #expect(try Data(contentsOf: saved.source(in: target.directory, useCut: false)) == Data([1, 2]))
        #expect(try Data(contentsOf: saved.source(in: target.directory)) == Data([3, 4]))
        let imported = try #require(ProjectReferenceLibrary.records(in: target.directory).first)
        #expect(imported.slug == asset.slug)
        #expect(try Data(contentsOf: #require(imported.artifactURL(for: .refpackVisual))) == Data([5, 6]))
    }

    @Test func approvingAnExistingPictureKeepsItsIDAndOriginalForShotRoutes() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let asset = project.newAsset(name: "Rust coat", role: .outfit)
        try project.storeAsset(asset)
        let picture = root.appendingPathComponent("coat.jpg")
        let cut = root.appendingPathComponent("cut.png")
        try Data([1]).write(to: picture)
        try Data([2]).write(to: cut)
        try project.addPictures([picture], cuts: [:], to: asset.id)
        let pending = try #require(project.assets.first?.picturesNeedingCut.first)
        let original = try pending.source(in: root)
        try project.approveCuts([original: cut], for: asset.id)
        let reopened = try #require(ProductionProject.open(at: root).assets.first)
        #expect(reopened.picturesNeedingCut.isEmpty)
        #expect(reopened.pictures.map(\.id) == [pending.id])
        let approved = try #require(reopened.pictures.first)
        #expect(try Data(contentsOf: approved.source(in: root)) == Data([2]))
        #expect(try Data(contentsOf: approved.source(in: root, useCut: false)) == Data([1]))
    }

    @Test func missingPictureRollsBackEntireAddition() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let person = project.newAsset(name: "Robin", role: .character)
        try project.storeAsset(person)
        let file = root.appendingPathComponent("source.png")
        try Data([0]).write(to: file)
        #expect(throws: Error.self) { try project.addPictures(
            [file, root.appendingPathComponent("missing.png")],
            cuts: [:],
            to: person.id
        ) }
        #expect(try ProductionProject.open(at: root).assets.first?.pictures.isEmpty == true)
        let pictures = root.appendingPathComponent("Cast & World/\(person.id.uuidString)/pictures")
        #expect(try FileManager.default.contentsOfDirectory(atPath: pictures.path).isEmpty)
    }

    @MainActor @Test func addCastAssetEditorAsksOnlyForNameAndRole() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults,
            secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        session.production = try ProductionProject.create(at: root)
        let controls = ShotControls(
            content: CastAssetEditor(session: session) { _ in },
            size: CGSize(width: 460, height: 240)
        )
        defer { controls.close() }
        try await controls.requireText("Add to Cast & World")
        try await controls.requireText("Role")
        func textFields(in view: NSView) -> [NSTextField] {
            let own = (view as? NSTextField).flatMap { $0.isEditable ? [$0] : nil } ?? []
            return own + view.subviews.flatMap { textFields(in: $0) }
        }
        let inputs = textFields(in: controls.host)
        #expect(inputs.map(\.placeholderString) == ["Name"])
        #expect(!controls.containsText("Description"))
    }
}
