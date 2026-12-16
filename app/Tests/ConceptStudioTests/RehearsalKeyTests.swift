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
        var picture = try await client.generate(recipe, inputs: [PictureInput(name: "Blockout", png: rehearsal)])
        let staging = try #require(store.staging(of: shot.id, last: false))
        picture.receipt.staging = staging
        var plan = ShotPlan(writtenShot: "Ada stops stirring.")
        try plan.setSource(
            picture.withFile { try project.importFramePicture($0, receipt: picture.receipt) },
            for: .first
        )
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

    /// With a plate the styled frame is drawn in the key's shape, so reshaping the key changes what it shows.
    @Test func reshapingTheKeyOverAPlateMarksThePictureStale() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, store, shot) = try staged()
        let scene = try #require(store.currentScene)
        let portrait = ShotCanvas(width: 1440, height: 2560)
        let bare = store.staging(of: shot.id, last: false)
        try store.perform(.setKeyCanvas(shot.id, portrait))
        #expect(!store.stagingChanged(since: bare, shotID: shot.id))
        try store.perform(.setKeyCanvas(shot.id, nil))

        let plate = LocationPlate(
            id: "kitchen",
            name: "Kitchen",
            file: "kitchen.png",
            size: .init(width: 1920, height: 1080), guides: .init()
        )
        try store.perform([.addPlate(scene.id, plate), .setShotPlate(shot.id, plate.id)])
        #expect(store.stagingChanged(since: bare, shotID: shot.id))
        let landscape = try #require(store.staging(of: shot.id, last: false))
        try store.perform(.setKeyCanvas(shot.id, portrait))
        #expect(store.stagingChanged(since: landscape, shotID: shot.id))
        store.undo()
        #expect(!store.stagingChanged(since: landscape, shotID: shot.id))
    }

    private func made(_ shade: String, from sources: [PictureSource]) async throws -> PictureSheet.Candidate {
        var recipe = PictureRecipe(model: .sunburst)
        recipe.prompt = shade
        let client = try ImageModelClient(
            keys: StaticKeyStore([.openai: "fixture"]),
            transport: Reply(png: painted(.init(width: 90, height: 160)))
        )
        let inputs = try sources.map { try $0.input() }
        return try await .init(client.generate(recipe, inputs: inputs), from: sources, sent: inputs)
    }

    /// Each attempt keeps the base and the rehearsal it was really made from, whatever is made after it.
    @Test func eachAttemptKeepsItsOwnBaseAndStaging() async throws {
        let staging = PictureReceipt.Staging(last: false, digest: "rehearsal")
        var blockout = try PictureSource(png: painted(.init(width: 90, height: 160)), name: "Blockout")
        blockout.staging = staging
        let other = try PictureSource(png: painted(.init(width: 160, height: 90)), name: "Postcard")

        let styled = try await made("Dusk", from: [blockout])
        #expect(try styled.base == blockout.input().png && styled.result.receipt.staging == staging)
        let words = try await made("Dusk", from: [])
        #expect(words.base == nil && words.result.receipt.staging == nil)
        let unrelated = try await made("Dusk", from: [other])
        #expect(try unrelated.base == other.input().png && unrelated.result.receipt.staging == nil)
        // The rehearsal still shapes a picture that was sent it second.
        let mixed = try await made("Dusk", from: [other, blockout])
        #expect(try mixed.base == other.input().png && mixed.result.receipt.staging == staging)
        // Editing a result again keeps the link, and leaves the earlier attempt alone.
        let warmer = try await made("Warmer", from: [styled.asBase])
        #expect(try warmer.base == styled.asBase.input().png && warmer.result.receipt.staging == staging)
        #expect(try styled.base == blockout.input().png)
    }

    @Test func theSheetWarnsAboutTheChosenAttemptAndKeepsNothingByItself() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(
            preferences: preferences.defaults, secrets: MemorySecretStore(["openai": "fixture"])
        )
        var blockout = try PictureSource(png: painted(.init(width: 90, height: 160)), name: "Blockout")
        blockout.staging = .init(last: false, digest: "rehearsal")
        var kept = 0
        // The list is empty now, but the chosen attempt was made from the rehearsal.
        let view = try await PictureSheet(
            session: session, purpose: .first, destination: "first frame", inputs: [], aspect: 9.0 / 16,
            attempts: [made("Dusk", from: [blockout])],
            caution: { $0.receipt.staging == nil ? nil : "Made from the rehearsal." }, keep: { _ in kept += 1 }
        )
        let controls = ShotControls(content: view)
        defer { controls.close() }
        try await controls.requireText("Made from the rehearsal.")
        #expect(controls.containsText("Base") && controls.containsText("Result"))
        #expect(kept == 0)
    }

    @Test func theStartingShapeFollowsTheShot() {
        let nearest = PictureRecipe.Shape.nearest
        #expect(nearest(9.0 / 16) == .vertical)
        #expect(nearest(16.0 / 9) == .wide && nearest(21.0 / 9) == .wide)
        #expect(nearest(1) == .square && nearest(4.0 / 3) == .landscape)
    }
}
