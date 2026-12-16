import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@Suite("Shot frame and pod canvas")
struct ShotFrameTests {
    private static func legacyShot(_ canvas: ShotCanvas) -> Shot {
        var shot = Shot.make(id: "shot", name: "Hall", takeID: "block", cameraMarkID: "camera")
        shot.canvas = canvas
        shot.prompt = ShotPrompt(text: "Dust in the hall.", sceneRevision: 0, writtenBy: "test")
        return shot
    }

    @MainActor private func store(with canvas: ShotCanvas) throws -> ShotsStore {
        var scene = PrevisScene.make(id: "scene", name: "Hall", takeID: "block", shotID: "shot", cameraMarkID: "camera")
        scene.shots[0] = Self.legacyShot(canvas)
        return try ShotsStore(
            catalog: .bundled(), document: ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            saveURL: nil
        )
    }

    @MainActor @Test func namedResolutionsMatchPythonIncludingThePodsNominalCinemaShape() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let script = """
        import ast, json, pathlib, runpy, sys
        root = pathlib.Path(sys.argv[1]) / 'pod/render/custom_nodes/ComfyUI-MMH3-ClipLoops'
        grid_canvas = runpy.run_path(str(root / 'canvas.py'))['grid_canvas']
        ratios = next(ast.literal_eval(node.value) for node in ast.parse((root / 'cockpit.py').read_text()).body
                      if isinstance(node, ast.Assign)
                      and any(getattr(t, 'id', None) == 'ASPECT_RATIOS' for t in node.targets))
        print(json.dumps([dict(name=name, mp=mp, size=grid_canvas(*shape, mp)) for name, shape in ratios.items()
                          for mp in [0.1, 0.5, 0.95, 1, 1.05, 2.4, 4]]))
        """
        struct Row: Decodable {
            let name: String
            let mp: Double
            let size: [Int]
        }
        let output = Pipe()
        let python = Process()
        python.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        python.arguments = ["python3", "-B", "-c", script, root.path]
        python.standardOutput = output
        try python.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        python.waitUntilExit()
        try #require(python.terminationStatus == 0)
        let rows = try JSONDecoder().decode([Row].self, from: data)
        let graph = try ShotPlan.graph()
        #expect(ShotAspect.choices.map(\.rawValue) == ["21:9", "16:9", "4:3", "1:1", "9:16"])
        for aspect in ShotAspect.allCases {
            let cases = rows.filter { $0.name == aspect.rawValue }
            try #require(cases.count == 7)
            let button = ShotAspect.choices.first { $0 == aspect }
            let store = try store(with: .init(width: 768, height: 1024))
            var plan = ShotPlan()
            for row in cases {
                let shot = try #require(store.currentShot)
                try plan.setFrame(for: shot, aspect: button, megapixels: row.mp, in: store)
                let edited = try #require(store.currentShot)
                #expect(edited.canvas.isValid)
                #expect(plan.namedAspect == button)
                let frame = ShotFrame(shot: edited, plan: plan)
                let size = try frame.resolution()
                #expect([size.width, size.height] == row.size)
                #expect(frame.aspect == aspect && frame.megapixels == row.mp)
                let request = try plan.request(for: edited, id: UUID(), seed: 7, inputs: [], graph: graph)
                #expect(request.controls[ShotPlan.megapixels.fieldID]?.doubleValue == row.mp)
                #expect(request.controls["18.aspect_ratio"]?.stringValue == row.name)
                #expect(request.controls["18.aspect_ratio.width"] == nil)
            }
        }
    }

    @Test func smallerScreenTestQuotesTheSubmittedCanvas() throws {
        let graph = try ShotPlan.graph()
        for size in [ShotCanvas(width: 768, height: 1024), .portrait, .init(width: 1024, height: 576)] {
            var shot = Self.legacyShot(size)
            var plan = ShotPlan()
            let original = ShotFrame(shot: shot, plan: plan)
            let option = try #require(original.smallerScreenTest)
            shot.canvas = option.choice.canvas
            plan.applyFrame(option.choice)
            let draft = ShotFrame(shot: shot, plan: plan)
            #expect(draft.aspect == original.aspect)
            if original.aspect == nil { #expect(shot.canvas.aspect == size.aspect) }
            #expect(draft.megapixels == original.megapixels / 4)
            let request = try plan.request(for: shot, id: UUID(), seed: 7, inputs: [], graph: graph)
            #expect(ShotFrame.resolution(for: request) == option.pixels)
            #expect(ShotFrame(shot: shot, plan: plan).smallerScreenTest == nil)
        }
    }

    @Test func untouchedLegacyShotsUseTheirOriginalNode18Inputs() throws {
        let oldPlan = """
        {"version":2,"recipeID":"clip","routes":[],"takeCount":4,"fixedSeed":7,"branches":["manualPrompts"],
         "controls":{"18.aspect_ratio.megapixels":0.5}}
        """
        let plan = try JSONDecoder().decode(ShotPlan.self, from: Data(oldPlan.utf8))
        let graph = try ShotPlan.graph()
        let cases: [(ShotCanvas, String, ShotCanvas)] = [
            (.init(width: 768, height: 1024), "3:4", .init(width: 640, height: 832)),
            (.portrait, "custom", .init(width: 512, height: 960)),
            // Although this is the pod's nominal cinema canvas, the old app submitted it as custom.
            (.init(width: 1536, height: 640), "custom", .init(width: 1088, height: 448)),
        ]
        for (oldCanvas, oldSelector, expected) in cases {
            let shot = Self.legacyShot(oldCanvas)
            let frame = ShotFrame(shot: shot, plan: plan)
            #expect(try frame.resolution() == expected)
            let request = try plan.request(for: shot, id: UUID(), seed: 7, inputs: [], graph: graph)
            #expect(request.controls["18.aspect_ratio"]?.stringValue == oldSelector)
            if oldSelector == "custom" {
                #expect(request.controls["18.aspect_ratio.width"]?.intValue == expected.width)
                #expect(request.controls["18.aspect_ratio.height"]?.intValue == expected.height)
                #expect(request.controls[ShotPlan.megapixels.fieldID] == nil)
            } else {
                #expect(request.controls[ShotPlan.megapixels.fieldID]?.doubleValue == 0.5)
                #expect(request.controls["18.aspect_ratio.width"] == nil)
            }
            #expect(shot.canvas == oldCanvas)
        }
    }

    @MainActor @Test func newProductionShotsDefaultToPortraitAndReopenAtTheSelectedMegapixels() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Rain")
        let first = try ShotFrame(shot: scene.shots[0], plan: project.plan(sceneID: scene.id, shot: scene.shots[0]))
        #expect(first.aspect == .portrait && first.megapixels == 0.5)
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults)
        session.production = project
        session.openScene(scene.id)
        session.newProductionShot(in: scene.id)
        let store = try #require(session.sceneShots)
        let added = try #require(store.currentShot)
        #expect(added.id != scene.shots[0].id)
        var plan = try project.plan(sceneID: scene.id, shot: added)
        let second = ShotFrame(shot: added, plan: plan)
        #expect(second.aspect == .portrait && second.megapixels == 0.5)
        try plan.setFrame(for: added, aspect: .cinema, megapixels: 4, in: store)
        try project.savePlan(plan, sceneID: scene.id, shotID: added.id)
        store.undo()
        #expect(store.currentShot == added)
        store.redo()
        try store.flush()
        let reopened = try ProductionProject.open(at: root)
        let saved = try #require(reopened.scenes[0].shots.first { $0.id == added.id })
        let reopenedPlan = try reopened.plan(sceneID: scene.id, shot: saved)
        let frame = ShotFrame(shot: saved, plan: reopenedPlan)
        #expect(reopenedPlan.namedAspect == .cinema)
        #expect(frame.aspect == .cinema && frame.megapixels == 4)
        #expect(saved.canvas.isValid && saved.canvas.width <= 2048)
        let render = try frame.resolution()
        #expect(render.width > 2048)
        // Fitting the render's shape to the document may round the shorter side by one grid cell.
        #expect(abs(Double(saved.canvas.height) - Double(saved.canvas.width) / render.aspect) <= 32)
    }

    @MainActor @Test func setupPersistsSameCanvasEditsAndRejectsCanvasChangesWhenSavingThePlanFails() throws {
        let store = try store(with: .portrait9x16)
        var plan = ShotPlan()
        let original = plan, originalDocument = store.document
        let shot = try #require(store.currentShot)
        #expect(throws: CocoaError.self) {
            try plan.setFrame(for: shot, aspect: .cinema, megapixels: 3, in: store) { _ in
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        #expect(plan == original && store.document == originalDocument)

        var saved: [ShotPlan] = []
        try plan.setFrame(for: shot, aspect: .cinema, megapixels: 3, in: store) { saved.append($0) }
        let capped = try #require(store.currentShot)
        let document = store.document
        try plan.setFrame(for: capped, megapixels: 4, in: store) { saved.append($0) }
        #expect(store.document == document)
        #expect(saved.map { $0.controls[ShotPlan.megapixels.fieldID]?.doubleValue } == [3, 4])
        #expect(saved.last == plan && plan.namedAspect == .cinema)
    }

    @MainActor @Test func openingAReadOnlyProductionKeepsTheGenerationFrameReadOnly() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Hall")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults)
        session.production = try ProductionProject.open(at: root)
        session.openScene(scene.id)
        let store = try #require(session.sceneShots)
        #expect(store.isReadOnly)
        var plan = try project.plan(sceneID: scene.id, shot: scene.shots[0])
        let original = plan
        #expect(throws: ShotsEditingError.self) {
            try plan.setFrame(for: scene.shots[0], aspect: .square, in: store)
        }
        #expect(plan == original && store.currentShot == scene.shots[0])
    }

    @MainActor @Test func plateAssignmentAndWrittenBlockingUseThePlateCanvasAfterASetupChoice() async throws {
        let document = ShotsSamples.plateStaging()
        let scene = document.scenes[0], shot = scene.shots[0]
        let store = try ShotsStore(catalog: .bundled(), document: document, saveURL: nil)
        var plan = ShotPlan(writtenShot: "Dust in the hall.")
        try plan.setFrame(for: shot, aspect: .cinema, megapixels: 1, in: store)
        try store.perform(.setShotPlate(shot.id, scene.plates[0].id))
        let fitted = try #require(store.currentShot)
        #expect(fitted.canvas == .portrait9x16)
        #expect(ShotFrame(shot: fitted, plan: plan).aspect == .portrait)

        try plan.setFrame(for: fitted, aspect: .square, in: store)
        _ = try await ShotsBlocking.block(rows: ["TS-01", "TS-02"], sceneID: scene.id, in: store) { row, _ in
            BlockingBrief(shot: row, characters: [.init(name: "Woman", frameX: 0.4)])
        }
        let blocked = try #require(store.currentScene?.shots.first { $0.id == shot.id })
        let created = try #require(store.currentShot)
        #expect(blocked.canvas == .portrait9x16 && created.id != shot.id && created.canvas == .portrait9x16)
        let request = try plan.request(for: blocked, id: UUID(), seed: 7, inputs: [], graph: .bundled())
        #expect(request.controls["18.aspect_ratio"]?.stringValue == "9:16")
        #expect(request.controls[ShotPlan.megapixels.fieldID]?.doubleValue == 1)
    }

    @MainActor @Test func editingOnlyMegapixelsOfACustomShotRetainsItsSourceShape() throws {
        let store = try store(with: .portrait)
        var plan = ShotPlan()
        let shot = try #require(store.currentShot)
        let initial = ShotFrame(shot: shot, plan: plan)
        let original = plan, originalDocument = store.document
        #expect(throws: StudioError.self) { try plan.setFrame(for: shot, megapixels: 0.1, in: store) }
        #expect(plan == original && store.document == originalDocument)
        try plan.setFrame(for: shot, megapixels: 1, in: store)
        let edited = try #require(store.currentShot)
        let frame = ShotFrame(shot: edited, plan: plan)
        #expect(plan.namedAspect == nil)
        #expect(frame.title == initial.title && frame.aspect == nil && frame.megapixels == 1)
        let size = try frame.resolution()
        let request = try plan.request(for: edited, id: UUID(), seed: 7, inputs: [], graph: .bundled())
        #expect(request.controls["18.aspect_ratio"]?.stringValue == "custom")
        #expect(request.controls["18.aspect_ratio.width"]?.intValue == size.width)
        #expect(request.controls["18.aspect_ratio.height"]?.intValue == size.height)
        #expect(request.controls[ShotPlan.megapixels.fieldID] == nil)
    }

    @MainActor @Test func blockoutCanvasChangeAfterSetupUsesTheSavedCanvasForDisplayAndSubmission() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Rain"), shot = scene.shots[0]
        let store = try ShotsStore(
            catalog: .bundled(), document: ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            saveURL: project.shotsURL(for: scene.id)
        )
        var plan = ShotPlan(writtenShot: "Rain on the windows.")
        try plan.setFrame(for: shot, aspect: .cinema, megapixels: 0.5, in: store)
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        let graph = try ShotPlan.graph()
        for canvas in [ShotCanvas(width: 768, height: 1024), .portrait] {
            try store.perform(.setCanvas(shot.id, canvas))
            try store.flush()
            let reopened = try ProductionProject.open(at: root)
            let saved = reopened.scenes[0].shots[0]
            let savedPlan = try reopened.plan(sceneID: scene.id, shot: saved)
            let frame = ShotFrame(shot: saved, plan: savedPlan)
            let request = try savedPlan.request(for: saved, id: UUID(), seed: 7, inputs: [], graph: graph)
            #expect(savedPlan.namedAspect == .cinema && saved.canvas == canvas)
            if canvas == .portrait {
                #expect(frame.title == "5:9" && frame.aspect == nil)
                #expect(try frame.resolution() == .init(width: 512, height: 960))
                #expect(request.controls["18.aspect_ratio"]?.stringValue == "custom")
                #expect(request.controls["18.aspect_ratio.width"]?.intValue == 512)
                #expect(request.controls["18.aspect_ratio.height"]?.intValue == 960)
                #expect(request.controls[ShotPlan.megapixels.fieldID] == nil)
            } else {
                #expect(frame.title == "3:4")
                #expect(try frame.resolution() == .init(width: 640, height: 832))
                #expect(request.controls["18.aspect_ratio"]?.stringValue == "3:4")
                #expect(request.controls[ShotPlan.megapixels.fieldID]?.doubleValue == 0.5)
                #expect(request.controls["18.aspect_ratio.width"] == nil)
            }
        }
    }

    @MainActor @Test func undoAndRedoOfASetupFrameEditRestoreItsMegapixelsAndAspect() throws {
        let store = try store(with: ShotCanvas(width: 704, height: 704))
        let graph = try ShotPlan.graph()
        var plan = ShotPlan(writtenShot: "Dust in the hall.")
        plan.controls[ShotPlan.megapixels.fieldID] = .double(0.5)
        let original = try #require(store.currentShot)
        #expect(ShotFrame(shot: original, plan: plan).aspect == .square)
        try plan.setFrame(for: original, megapixels: 1, in: store)
        let edited = try #require(store.currentShot)
        #expect(try ShotFrame(shot: edited, plan: plan).resolution() == .init(width: 992, height: 992))

        store.undo()
        #expect(store.historyRestores == 1)
        let undone = try #require(store.currentShot)
        let followed1 = plan.followHistory(to: undone)
        #expect(followed1)
        let restored = ShotFrame(shot: undone, plan: plan)
        #expect(undone.canvas == original.canvas)
        #expect(restored.aspect == .square && restored.megapixels == 0.5)
        #expect(try restored.resolution() == .init(width: 704, height: 704))
        let request = try plan.request(for: undone, id: UUID(), seed: 7, inputs: [], graph: graph)
        #expect(request.controls["18.aspect_ratio"]?.stringValue == "1:1")
        #expect(request.controls[ShotPlan.megapixels.fieldID]?.doubleValue == 0.5)

        store.redo()
        let redone = try #require(store.currentShot)
        let followed2 = plan.followHistory(to: redone)
        #expect(followed2)
        let again = ShotFrame(shot: redone, plan: plan)
        #expect(again.aspect == .square && again.megapixels == 1)

        store.undo()
        let followed3 = try plan.followHistory(to: #require(store.currentShot))
        #expect(followed3)
        try plan.setFrame(for: #require(store.currentShot), aspect: .cinema, in: store)
        store.undo()
        let followed4 = try plan.followHistory(to: #require(store.currentShot))
        #expect(followed4)
        let back = try ShotFrame(shot: #require(store.currentShot), plan: plan)
        #expect(back.aspect == .square && back.megapixels == 0.5)
    }
}
