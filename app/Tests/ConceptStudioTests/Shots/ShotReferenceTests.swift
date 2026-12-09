import AppKit
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI
import Testing

@MainActor
struct ShotReferenceTests {
    @Test
    func cameraReferenceSurvivesReopeningAndUndoWithoutChangingBlocking() throws {
        let project = temporaryTestDirectory("shot-reference")
        defer { try? FileManager.default.removeItem(at: project) }
        let url = ShotsDocumentFile.url(in: project)
        let document = ShotsSamples.twoPersonWalk(small: true)
        try ShotsDocumentFile.save(document, to: url)
        let catalog = try ContentCatalog.bundled()
        let store = try ShotsStore(catalog: catalog, document: ShotsDocumentFile.load(from: url).document, saveURL: url)
        let shot = try #require(store.currentShot)
        #expect(shot.reference == nil)
        let renderRequest = try #require(ShotCameraRenderRequest.make(from: store))

        let source = project.appendingPathComponent("storyboard.tiff")
        let image = try ViewportLookThroughTests().makeSolidImage(width: 32, height: 16, red: 200)
        let bytes = try #require(NSBitmapImageRep(cgImage: image).tiffRepresentation)
        try bytes.write(to: source)
        try store.importReference(from: source, shotID: shot.id)
        let initial = try #require(store.currentShot?.reference)
        #expect(initial.opacity == 0.5)
        try store.importReference(from: source, shotID: shot.id)
        try FileManager.default.removeItem(at: source)
        var replaced = try #require(store.currentShot?.reference)
        #expect(replaced.fileName != initial.fileName)
        let copy = try #require(store.referenceURL(replaced))
        #expect(try Data(contentsOf: copy) == bytes)
        #expect(NSImage(contentsOf: copy)?.isValid == true)
        store.undo()
        #expect(store.currentShot?.reference == initial)
        store.redo()
        replaced.opacity = 0.25
        try store.perform(.setReference(shot.id, replaced), coalescing: true)
        try store.perform(.setReference(shot.id, nil))
        #expect(store.currentShot?.reference == nil)
        store.undo()
        #expect(ShotCameraRenderRequest.make(from: store) == renderRequest)
        try store.flush()

        let reopened = try ShotsDocumentFile.load(from: url)
        #expect(reopened.notice == nil)
        #expect(reopened.document.scenes.first?.shots.first?.reference == replaced)
        #expect(try Data(contentsOf: copy) == bytes)
    }

    @Test
    func cameraImageFitsAndBlendsTheReferenceInsideTheCanvas() throws {
        let images = ViewportLookThroughTests()
        let camera = try images.makeSolidImage(width: 32, height: 32, red: 20)
        let drawing = try images.makeSolidImage(width: 32, height: 16, red: 230)
        let reference = NSImage(cgImage: drawing, size: NSSize(width: 32, height: 16))
        func redSamples(opacity: Double) throws -> (margin: UInt8, centre: UInt8) {
            let content = ShotCameraView.cameraImage(
                camera, reference: reference, opacity: opacity, size: CGSize(width: 32, height: 32)
            )
            let image = try #require(ImageRenderer(content: content).cgImage)
            let rgb = try images.decodedSRGBBytes(of: image)
            return (rgb[3 * (2 * 32 + 16)], rgb[3 * (16 * 32 + 16)])
        }
        let hidden = try redSamples(opacity: 0), blended = try redSamples(opacity: 0.5)
        let opaque = try redSamples(opacity: 1)
        #expect(hidden.margin == hidden.centre)
        #expect(blended.margin == hidden.margin && opaque.margin == hidden.margin)
        #expect(Int(opaque.centre) - Int(hidden.centre) > 180)
        #expect(blended.centre > hidden.centre && blended.centre < opaque.centre)
    }

    @Test
    func packageIsIdenticalWithEditorReferencesOnTheExportedAndNeighbouringShot() async throws {
        let catalog = try ContentCatalog.bundled()
        let store = ShotsStore(catalog: catalog, document: ShotsSamples.twoPersonWalk(small: true), saveURL: nil)
        let id = try #require(store.currentShotID)
        try store.perform(.duplicateShot(id, newID: "neighbour"))
        let clean = try #require(store.currentScene)
        let reference = ShotReference(fileName: "reference_a1b2c3d4e5f6", opacity: 0.75)
        try store.perform([.setReference(id, reference), .setReference("neighbour", reference)])
        let project = temporaryTestDirectory("reference-export")
        defer { try? FileManager.default.removeItem(at: project) }
        let exporter = try ShotExporter(catalog: catalog)
        func export(_ scene: PrevisScene) async throws -> ExportedPackage {
            try await exporter.export(
                scene: scene, shotID: id, options: ExportOptions(passes: [], renderKeys: ShotFrameRenderer.isAvailable),
                to: FolderDestination(parent: project), progress: { _ in }
            )
        }
        let baseline = try await export(clean)
        let annotated = try await export(#require(store.currentScene))
        #expect(baseline.manifest == annotated.manifest)
        for file in baseline.manifest.files {
            let original = try Data(contentsOf: baseline.url.appendingPathComponent(file.path))
            #expect(try Data(contentsOf: annotated.url.appendingPathComponent(file.path)) == original)
        }
    }

    @Test
    func editingAnotherSceneInTheSameBatchKeepsTheReferencedShotsRevision() throws {
        var document = ShotsSamples.twoPersonWalk(small: true)
        let other = PrevisScene.make(
            id: "other",
            name: "Other",
            takeID: "otherTake",
            shotID: "otherShot",
            cameraMarkID: "otherMark"
        )
        document.scenes.append(other)
        let store = try ShotsStore(catalog: ContentCatalog.bundled(), document: document, saveURL: nil)
        let shot = try #require(store.currentShot)
        let revision = try #require(store.currentScene?.revision)
        let reference = ShotReference(fileName: "reference_a1b2c3d4e5f6", opacity: 0.5)
        try store.perform([.setReference(shot.id, reference), .renameScene(other.id, name: "New name")])
        #expect(store.currentScene?.revision == revision)
        #expect(store.document.scenes.last?.revision == other.revision + 1)
    }

    @Test
    func invalidReferenceIsRejectedBeforeSavingOrOpeningAFile() throws {
        let store = try ShotsStore(
            catalog: ContentCatalog.bundled(), document: ShotsSamples.twoPersonWalk(small: true),
            saveURL: ShotsDocumentFile.url(in: temporaryTestDirectory())
        )
        let id = try #require(store.currentShotID)
        for invalid in [
            ShotReference(fileName: "../storyboard", opacity: 0.5),
            ShotReference(fileName: "reference_000000000001", opacity: 1.1),
        ] {
            #expect(throws: ShotsError.self) { try store.perform(.setReference(id, invalid)) }
            #expect(store.referenceURL(invalid) == nil)
        }
        #expect(store.currentShot?.reference == nil)
    }
}
