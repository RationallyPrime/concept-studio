import AppKit
import ConceptCore
@testable import ConceptStudio
import PrevisCore
import ShotsMedia
import Testing

@Suite("Staging key-frame sources")
@MainActor
struct ShotStagingSourceTests {
    @Test(arguments: [ShotFrameEndpoint.first, .last])
    func legacyEndpointKeepsItsBlockoutRequest(endpoint: ShotFrameEndpoint) throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Hall")
        let shot = scene.shots[0]
        let other: ShotFrameEndpoint = endpoint == .first ? .last : .first
        let folder = root.appendingPathComponent("scenes/\(scene.id)/shots/\(shot.id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("plan.json")
        let legacy = """
        {"version":4,"writtenShot":"Light in the hall.","fixedSeed":42,"routes":[],
        "branches":["manualPrompts","\(endpoint.branch.rawValue)"],"controls":{}}
        """
        let bytes = Data(legacy.utf8)
        try bytes.write(to: file)
        let migrated = try project.plan(sceneID: scene.id, shot: shot)
        #expect(migrated.version == ShotPlan.currentVersion)
        #expect(migrated.source(for: endpoint) == .blockout && migrated.source(for: other) == .none)
        #expect(try Data(contentsOf: file) == bytes)
        let id = try #require(UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF"))
        let graph = try ShotPlan.graph()
        let address = H3CockpitFieldAddress(node: endpoint == .first ? "88" : "90", input: "image")
        let key = TakeInput(
            role: endpoint.branch.rawValue, slot: endpoint.branch.rawValue, socket: address,
            digest: "fixture", retainedPath: "inputs/fixture/key.png"
        )
        let request = try migrated.request(for: shot, id: id, seed: 42, inputs: [key], graph: graph)
        #expect(request.branches == [.manualPrompts, endpoint.branch])
        #expect(request.stillGuideFrames == [endpoint == .first ? 0 : shot.frameCount - 1])
        #expect(request.blockoutMarks.isEmpty)
        #expect(request.controls[address.fieldID] == .string("key.png"))
        #expect(request.graph[other == .first ? "88" : "90"] == nil)
        // Complete requests captured on d31ba56 before the Staging change. Only the unordered branch set is sorted.
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        object["branches"] = request.branches.map(\.rawValue).sorted()
        let expected = endpoint == .first
            ? "feb2582aa921bd0023e4be9aad931b1b8f0c547d2c1aa13290ab52ce7792f799"
            : "fff7222558bcbebe1dd3b32339fc7f997c1ecd4df680cb741540159fd673e0f9"
        #expect(try sha256(JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) == expected)
        try project.savePlan(migrated, sceneID: scene.id, shotID: shot.id)
        let reopened = try ProductionProject.open(at: root).plan(sceneID: scene.id, shot: shot)
        let saved = try reopened.request(for: shot, id: id, seed: 42, inputs: [key], graph: graph)
        #expect(saved.graph == request.graph && saved.branches == request.branches && saved.beats == request.beats)
    }

    @Test func copiedPictureSurvivesRemovalAndFreezesTheCanvasCropAtBothImageSockets() async throws {
        let root = temporaryTestDirectory(), original = temporaryTestDirectory().appendingPathExtension("png")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: original)
        }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Opening")
        scene.shots[0].canvas = ShotCanvas(width: 64, height: 64)
        let shot = scene.shots[0]
        let context = try #require(CGContext(
            data: nil, width: 128, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 128, height: 64))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 32, y: 0, width: 64, height: 64))
        context.clear(CGRect(x: 60, y: 0, width: 8, height: 64))
        let bitmap = try NSBitmapImageRep(cgImage: #require(context.makeImage()))
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: original)
        let source = try project.importFramePicture(original)
        try FileManager.default.removeItem(at: original)
        var plan = ShotPlan(writtenShot: "Dust settles.")
        for endpoint in ShotFrameEndpoint.allCases {
            plan.setSource(source, for: endpoint)
        }
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        let reopened = try ProductionProject.open(at: root)
        let saved = try reopened.plan(sceneID: scene.id, shot: shot)
        #expect(saved.source(for: .first) == source && saved.source(for: .last) == source)
        let preview = try #require(try await reopened.externalFrame(source, scene: scene, shot: shot))
        let previewPixels = NSBitmapImageRep(cgImage: preview.image)
        let center = try #require(previewPixels.colorAt(x: 32, y: 32)?.usingColorSpace(.deviceRGB))
        #expect(center.alphaComponent == 1 && center.redComponent < 0.1)
        let take = try await reopened.freezeTake(scene: scene, shot: shot, plan: saved, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        #expect(take.inputs.map(\.role) == ["startFrame", "endFrame"])
        #expect(take.request.stillGuideFrames == [0, shot.frameCount - 1])
        for (input, node) in zip(take.inputs, ["88", "90"]) {
            #expect(input.socket == H3CockpitFieldAddress(node: node, input: "image"))
            let url = root.appendingPathComponent(input.retainedPath)
            #expect(take.request.controls["\(node).image"] == .string(url.lastPathComponent))
            let pixels = try #require(NSBitmapImageRep(data: Data(contentsOf: url)))
            #expect(pixels.pixelsWide == 64 && pixels.pixelsHigh == 64)
            for x in [1, 32, 62] {
                let color = try #require(pixels.colorAt(x: x, y: 32)?.usingColorSpace(.deviceRGB))
                #expect(x == 32 ? color.redComponent < 0.1 : color.redComponent > 0.9)
            }
        }
    }

    @Test func previousShotOptionExplainsBothUnavailableCases() {
        var scene = PrevisScene.make(id: "scene", name: "Arrival", takeID: "block", shotID: "first", cameraMarkID: "a")
        let previous = scene.shots[0]
        let next = Shot.make(id: "next", name: "Inside", takeID: previous.blockingTakeID, cameraMarkID: "b")
        scene.shots.append(next)
        var edit = SceneEdit()
        #expect(PreviousShotFrame(scene: scene, shotID: previous.id, edit: edit).unavailableReason ==
            "This is the first shot in the scene.")
        #expect(PreviousShotFrame(scene: scene, shotID: next.id, edit: edit).unavailableReason ==
            "The previous shot has no chosen take.")
        edit.chosenTakeByShot[previous.id] = UUID().uuidString
        #expect(PreviousShotFrame(scene: scene, shotID: next.id, edit: edit).unavailableReason == nil)
    }

    @Test func previousSourceFollowsSceneOrderAndFreezesTheChosenTakesFinalPicture() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Arrival")
        let previous = scene.shots[0]
        var shot = Shot.make(id: "next", name: "Inside", takeID: previous.blockingTakeID, cameraMarkID: "camera")
        shot.canvas = ShotCanvas(width: 128, height: 64)
        scene.shots.append(shot)
        // Rendering reads the shot's earlier takes, so the shot must be saved like any shot in the app.
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]), to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()
        let take = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: previous.id, frames: 4
        )
        let choice = try await project.prepareChoice(sceneID: scene.id, shotID: previous.id, takeID: take.id)
        try project.commitChoice(choice)
        _ = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: previous.id, frames: 9)
        var plan = ShotPlan(writtenShot: "The door opens.")
        plan.setSource(.previousShot, for: .first)
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        let saved = try project.plan(sceneID: scene.id, shot: shot)
        #expect(saved.source(for: .first) == .previousShot)
        let frozen = try await project.freezeTake(scene: scene, shot: shot, plan: saved, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        #expect(frozen.inputs.map(\.role) == ["startFrame"])
        let input = try #require(frozen.inputs.first)
        let url = root.appendingPathComponent(input.retainedPath)
        #expect(input.sourceID?.contains(take.id.uuidString) == true)
        #expect(frozen.request.controls["88.image"] == .string(url.lastPathComponent))
        let pixels = try #require(NSBitmapImageRep(data: Data(contentsOf: url)))
        var label = 0
        for bit in 0 ..< 4 {
            let x = pixels.pixelsWide * (bit * 2 + 1) / 8
            let color = try #require(pixels.colorAt(x: x, y: pixels.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
            if color.redComponent > 0.5 { label |= 1 << bit }
        }
        #expect(label == 11) // The chosen movie contains frames labelled 8, 9, 10 and 11.
    }
}
