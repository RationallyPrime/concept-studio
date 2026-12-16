import AppKit
import ConceptCore
@testable import ConceptStudio
import PrevisCore
import SwiftUI
import Testing

extension ShotStepNavigationTests {
    @Test(arguments: [ShotStep.setup, .cast, .staging])
    func switchChangesOnlyTheVisibleSettings(_ step: ShotStep) async throws {
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults, secrets: MemorySecretStore(),
            computeURL: directory.appendingPathComponent("compute.json")
        )
        var project = try ProductionProject.create(at: directory)
        let actor = project.newAsset(name: "Reader", role: .character)
        try project.storeAsset(actor)
        let scene = try project.createScene(named: "Reading room"), shot = scene.shots[0]
        var plan = ShotPlan(writtenShot: "The reader closes the book.", fixedSeed: 87)
        plan.controls.merge([
            "49.preset": .string("Custom"), "49.preset.steps": .int(11),
            "35.reference_sections": .string("The room has tall windows."),
            "35.negative": .string("Camera shake."), "300.nag_scale": .double(6.25),
            "300.feta_weight_per_frame": .double(0.19), "15.crf": .int(29),
            "49.preset.refine_denoise": .double(0.37), "15.notes": .string("Evening take."),
        ]) { _, new in new }
        let record = try await project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled(), adapterFolder: { _ in throw CancellationError() }
        )
        #expect(record.request.controls["15.crf"]?.intValue == 29)
        #expect(record.request.controls["49.preset.refine_denoise"]?.doubleValue == 0.37)
        #expect(record.request.controls["300.feta_weight_per_frame"]?.doubleValue == 0.19)
        try project.saveTake(record, sceneID: scene.id)
        if step == .cast {
            _ = try writeTestRefPackBuild(
                in: directory, slug: actor.slug, name: actor.name, role: .character,
                buildID: "saved-build", description: "Slender reader.", seedByte: 1
            )
            plan.routes = [ShotRoute(slug: actor.slug, method: .refpack, buildID: "saved-build")]
        }
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        session.production = project
        session.openScene(scene.id)
        let controls = ShotControls(session: session)
        defer { controls.close() }
        try await controls.press("\(step.rawValue) \(step.title)")
        for advanced in [false, true, false] {
            if session.advancedUser != advanced { try await controls.press("Advanced") }

            if step == .staging {
                try await controls.requireText("Open Blockout")
                try #require(await eventually(within: 5) { controls.containsText("Blocking settings") == advanced })
            }
            if step == .setup {
                try await controls.requireText("Duration")
                try #require(await eventually { controls.containsText("Run Name") == advanced })
                for label in ["Run Number", "Render model", "Megapixels", "Speed", "FETA", "Attention and precision"] {
                    #expect(controls.containsText(label) == advanced, "Visibility of \(label)")
                }
                if !advanced { #expect(!controls.containsText("FETA weight")) }
                let saved = try project.plan(sceneID: scene.id, shot: shot)
                #expect(saved == plan)
                let seed = try #require(saved.fixedSeed)
                let candidate = try saved.request(
                    for: shot, id: record.id, seed: seed, inputs: [], graph: .bundled()
                )
                #expect(try comparableRequest(candidate) == comparableRequest(record.request))
                if advanced {
                    #expect(controls.value(of: "FETA weight") == 0.19.formatted())
                }
            }
        }
        if step == .cast {
            let adapter = ShotRouteEditor(
                session: session, project: project, route: .constant(ShotRoute(slug: actor.slug, method: .adapter)),
                takeVariant: .fl2va, model: .h3, outfits: [], wornOutfit: .constant(nil)
            )
            let inspector = ShotControls(content: adapter)
            defer { inspector.close() }

            #expect(!inspector.containsText("Strength"))
            session.advancedUser = true
            try await inspector.requireText("Strength")
        }
    }

    @Test func guidanceDefaultsAndEditedWeightPersist() async throws {
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults, secrets: MemorySecretStore(),
            computeURL: directory.appendingPathComponent("compute.json")
        )
        var project = try ProductionProject.create(at: directory)
        let scene = try project.createScene(named: "Hall")
        session.production = project
        session.openScene(scene.id)
        session.showShotStep(.setup)
        session.advancedUser = true
        let controls = ShotControls(session: session)
        defer { controls.close() }
        for label in ["NAG", "FETA"] {
            try await controls.requireText(label)
            let toggle = try #require(controls.find(label, control: true))
            #expect(toggle.accessibilityRole?() == .checkBox)
            let value: Any? = toggle.accessibilityValue?()
            #expect(value as? NSNumber == 1, "\(label) should be switched on")
        }
        #expect(controls.value(of: "FETA weight") == 0.25.formatted())
        let weight = try #require(controls.find("FETA weight", control: true) as? NSCell)
        let input = try #require(weight.controlView as? NSTextField)
        input.selectText(nil)
        let editing = try #require(input.currentEditor() as? NSTextView)
        editing.insertText(0.38.formatted(), replacementRange: NSRange(location: 0, length: editing.string.utf16.count))
        editing.insertNewline(nil)
        try #require(await eventually(within: 3) {
            let saved = try? project.plan(sceneID: scene.id, shot: scene.shots[0])
            return saved?.controls["300.feta_weight_per_frame"]?.doubleValue == 0.38
                && saved?.controls["300.feta_weight"] == nil
        })
    }

    private func comparableRequest(_ request: TakeRequest) throws -> JSONObject {
        var fields = try #require(JSONValue(encoding: request).objectValue)
        // Branches form a Set. Its iteration order can differ between two equal requests.
        fields["branches"] = .array(request.branches.map(\.rawValue).sorted().map(JSONValue.string))
        return fields
    }
}
