import AppKit
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// Styling the rehearsal's first frame into a shot key. The image service is a recorded reply.
@MainActor @Suite("Styled opening from the rehearsal")
struct RehearsalKeyTests {
    private let root = temporaryTestDirectory("rehearsal-key")

    private struct Reply: HTTPTransport {
        let png: Data

        func send(_: URLRequest) async throws -> HTTPResponse {
            try HTTPResponse(status: 200, body: JSONSerialization.data(withJSONObject: [
                "data": [["b64_json": png.base64EncodedString()]],
            ]))
        }
    }

    private func painted(_ size: PixelSize) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.8, green: 0.2, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return try MediaEditor.png(#require(context.makeImage()))
    }

    private func staged() throws -> (ProductionProject, ShotsStore, Shot) {
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Kitchen")
        scene.entities = [PrevisEntity(
            id: "ada", assetID: "person.woman", name: "Ada", placement: .init(position: .zero, heading: 0, scale: 1)
        )]
        scene.shots[0].setRenderModel(.ltx25)
        let document = ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene])
        try ShotsDocumentFile.save(document, to: project.shotsURL(for: scene.id))
        try project.reloadScenes()
        let store = try ShotsStore(catalog: .bundled(), document: document, saveURL: nil)
        return (project, store, scene.shots[0])
    }

    @Test func theAcceptedPictureReopensAsTheKeyAndIsWhatLTXIsSent() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, store, shot) = try staged()
        let scene = try #require(store.currentScene)
        let rehearsal = try await MediaEditor.png(store.pictureGuide(shot: shot, directory: root))
        var recipe = PictureRecipe(model: .sunburst)
        recipe.prompt = "A 1970s kitchen at dusk. Keep the camera and her pose."
        let client = try ImageModelClient(
            keys: StaticKeyStore([.openai: "fixture"]), transport: Reply(png: painted(shot.canvas.pixelSize))
        )
        let picture = try await client.generate(recipe, inputs: [PictureInput(name: "Blockout", png: rehearsal)])
        let staging = try #require(store.staging(of: shot.id, last: false))
        var plan = ShotPlan(writtenShot: "Ada stops stirring.")
        try plan.setSource(project.keepFramePicture(picture, staging: staging), for: .first)
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)

        let reopened = try ProductionProject.open(at: root)
        let saved = try reopened.plan(sceneID: scene.id, shot: shot)
        guard case let .picture(path) = saved.source(for: .first) else { Issue.record("No key"); return }
        let kept = root.appendingPathComponent(path)
        #expect(try Data(contentsOf: kept) == picture.png)
        let receipt = try #require(PictureReceipt.read(kept))
        #expect(receipt.recipe.prompt == recipe.prompt && receipt.inputs.map(\.sha256) == [sha256(rehearsal)])
        #expect(receipt.staging == staging)

        let take = try await reopened.freezeTake(scene: scene, shot: shot, plan: saved, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        #expect(take.request.renderModel == .ltx25 && take.inputs.map(\.role) == ["startFrame"])
        let sent = try root.appendingPathComponent(#require(take.inputs.first).retainedPath)
        let pixels = try #require(NSBitmapImageRep(data: Data(contentsOf: sent)))
        let colour = try #require(pixels.colorAt(x: 40, y: 40)?.usingColorSpace(.deviceRGB))
        #expect(colour.redComponent > 0.6 && colour.greenComponent < 0.4)
    }

    /// Only what the styled frame shows makes it stale.
    @Test func movingTheActorOrTheCameraMarksThePictureStaleButLaterActionDoesNot() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, store, shot) = try staged()
        let staging = store.staging(of: shot.id, last: false)
        func stale() -> Bool {
            store.stagingChanged(since: staging, shotID: shot.id)
        }
        #expect(staging != nil && !stale())
        #expect(!store.stagingChanged(since: nil, shotID: shot.id))
        try store.perform(.renameShot(shot.id, name: "Stirring"))
        try store.perform(.renameEntity("ada", name: "Ada Lind"))
        try store.perform(.setFrameCount(shot.id, 49))
        #expect(!stale())
        try store.perform(.setPlacement("ada", .init(position: Vec3(1, 0, 0), heading: 0, scale: 1)))
        #expect(stale())
        store.undo()
        #expect(!stale())
        var mark = try #require(store.currentScene?.shots.first?.camera.marks.first)
        mark.focalLength += 20
        try store.perform(.updateCameraMark(shot.id, mark))
        #expect(stale())
    }

    @Test func theSheetShowsBothPicturesAndTheCautionAndClosingItKeepsNothing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(
            preferences: preferences.defaults, secrets: MemorySecretStore(["openai": "fixture"])
        )
        var kept = 0
        let view = try PictureSheet(
            session: session, purpose: .first, destination: "first frame",
            inputs: [PictureSource(png: painted(.init(width: 90, height: 160)), name: "Blockout")],
            aspect: 9.0 / 16, caution: { "The staging has changed since this picture was made." },
            transport: Reply(png: painted(.init(width: 90, height: 160))), keep: { _ in kept += 1 }
        )
        let controls = ShotControls(content: view)
        defer { controls.close() }
        #expect(!controls.containsText("The staging has changed"))
        try await controls.write("Dusk", in: "Picture direction")
        try await waitUntil { controls.find("Generate with OpenAI", control: true)?.isAccessibilityEnabled?() == true }
        try await controls.press("Generate with OpenAI")
        try await controls.requireText("Base")
        try await controls.requireText("Result")
        try await controls.requireText("The staging has changed since this picture was made.")
        #expect(kept == 0)
    }

    @Test func theStartingShapeFollowsTheShot() {
        let nearest = PictureRecipe.Shape.nearest
        #expect(nearest(9.0 / 16) == .vertical)
        #expect(nearest(16.0 / 9) == .wide && nearest(21.0 / 9) == .wide)
        #expect(nearest(1) == .square && nearest(4.0 / 3) == .landscape)
    }
}
