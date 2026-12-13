import AppKit
import ConceptCore
@testable import ConceptStudio
import PrevisCore
import SwiftUI
import Testing

extension ShotStepNavigationTests {
    @Test(arguments: ShotStep.allCases)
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
            try await verifyShotSettings(step, advanced: advanced, controls: controls)
            if step == .setup {
                try await controls.requireText(advanced ? "Custom" : "Saved speed")
                let saved = try project.plan(sceneID: scene.id, shot: shot)
                #expect(saved == plan)
                let seed = try #require(saved.fixedSeed)
                let candidate = try saved.request(
                    for: shot, id: record.id, seed: seed, inputs: [], graph: .bundled()
                )
                #expect(try comparableRequest(candidate) == comparableRequest(record.request))
                if advanced {
                    #expect(controls.value(of: "FETA weight") == 0.19.formatted())
                    for label in ["NAG", "FETA"] {
                        let toggle = try #require(controls.find(label, control: true))
                        #expect(toggle.accessibilityRole?() == .checkBox)
                    }
                    let nag = try #require(controls.find("NAG", control: true)?.accessibilityFrame?())
                    let strength = try #require(controls.find("Strength", control: true)?.accessibilityFrame?())
                    #expect(abs(nag.midY - strength.midY) <= 3, "NAG and Strength must share the label line")
                    try controls.requireColumnFit(heading: "Creative Direction")
                    try controls.requireColumnFit(heading: "Generation")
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
            try await inspector.requireInfo(ShotStepHelp.adapter)
            #expect(!inspector.containsText("Strength"))
            session.advancedUser = true
            try await inspector.requireText("Strength")
        }
    }

    @Test(arguments: [ShotFieldSection.speed, .speedModifiers, .production, .blocking])
    func expandedSettingsShowEveryApplicableEditor(_ section: ShotFieldSection) async throws {
        var plan = ShotPlan()
        plan.branches.insert(.controlVideo)
        plan.controls["49.preset"] = .string("Custom")
        plan.controls["71.color_match"] = .string("mkl")
        let controls = ShotControls(content: VStack {
            ShotAdvancedControls(section: section, plan: .constant(plan))
        })
        defer { controls.close() }
        let expected: [String] = switch section {
        case .speed: ["Generation steps", "Generation sampler", "Generation scheduler", "Refine denoise"]
        case .speedModifiers: ["Speed LoRA strength", "Video sigma shift", "Audio sigma shift", "Manual sigmas"]
        case .production: ["Run notes"]
        case .blocking: [
                "Control strength",
                "Control start fraction",
                "Control end fraction",
                "Anchor offset",
                "Anchor colour match",
                "Colour match strength",
            ]
        default: []
        }
        for label in expected {
            try await controls.requireText(label)
        }
        for field in try #require(ShotPlan.catalog).fields where !expected.contains(field.label) {
            #expect(!controls.containsText(field.label), "Unexpected editor: \(field.label)")
        }
    }

    @Test(arguments: [CGSize(width: 1240, height: 820), CGSize(width: 980, height: 680)])
    func defaultGuidanceSwitchesAndLayout(size: CGSize) async throws {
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
        let controls = ShotControls(content: StudioRootView(session: session), size: size)
        defer { controls.close() }
        for label in ["NAG", "FETA"] {
            try await controls.requireText(label)
            let toggle = try #require(controls.find(label, control: true))
            #expect(toggle.accessibilityRole?() == .checkBox)
            let value: Any? = toggle.accessibilityValue?()
            #expect(value as? NSNumber == 1, "\(label) should be switched on")
        }
        #expect(controls.value(of: "FETA weight") == 0.25.formatted())
        let nag = try #require(controls.find("NAG", control: true)?.accessibilityFrame?())
        let strength = try #require(controls.find("Strength", control: true)?.accessibilityFrame?())
        let label = try #require(controls.find("Negative Guidance")?.accessibilityFrame?())
        let reference = try #require(controls.find("References")?.accessibilityFrame?())
        let editor = try #require(controls.find("Negative Guidance", control: true)?.accessibilityFrame?())
        #expect(label.height == reference.height)
        #expect(nag.minX >= label.maxX)
        #expect(nag.maxX <= editor.maxX + 1)
        #expect(strength.maxX <= editor.maxX + 1)
        let inline = abs(nag.midY - strength.midY) <= 3
        if size.width == 1240 {
            #expect(inline)
        } else if !inline {
            #expect(strength.maxY <= label.minY)
            #expect(strength.minY >= editor.maxY)
        }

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

    private func verifyShotSettings(_ step: ShotStep, advanced: Bool, controls: ShotControls) async throws {
        let basicHelp: [String]
        let advancedHelp: [String]
        let advancedFields: [String]
        switch step {
        case .setup:
            basicHelp = [
                ShotStepHelp.production,
                ShotStepHelp.direction,
                ShotStepHelp.audio,
                ShotStepHelp.generation,
                ShotStepHelp.speed,
            ]
            advancedHelp = [ShotStepHelp.references, ShotStepHelp.negative, ShotStepHelp.seed, ShotStepHelp.feta]
            advancedFields = [
                "Run notes",
                "References",
                "Negative Guidance",
                "NAG",
                "Strength",
                "Seed",
                "FETA",
                "FETA weight",
                "Speed settings",
            ]
        case .cast:
            basicHelp = [
                ShotStepHelp.cast,
                ShotStepHelp.pictures,
                ShotStepHelp.method,
                ShotStepHelp.wears,
                ShotStepHelp.referencePack,
            ]
            advancedHelp = []
            advancedFields = []
        case .staging:
            basicHelp = [
                ShotStepHelp.frameSource,
                ShotStepHelp.frameWells,
                ShotStepHelp.blocking,
                ShotStepHelp.blockingPreview,
            ]
            advancedHelp = [ShotStepHelp.blockingSettings]
            advancedFields = ["Blocking settings", "Anchor offset", "Anchor colour match"]
        case .takes:
            basicHelp = [ShotStepHelp.takes, ShotStepHelp.takePreview, ShotStepHelp.takeDetails]
            advancedHelp = []
            // "This take" shows Speed, Frame and Seed to everyone (the Takes mockup).
            advancedFields = []
        }
        for text in [ShotStepHelp.advanced] + basicHelp + (advanced ? advancedHelp : []) {
            try await controls.requireInfo(text)
        }
        controls.requireHiddenSettings(on: step)
        if step == .cast { #expect(!controls.containsText("Strength")) }
        for label in advancedFields {
            try #require(await eventually(within: 5) { controls.containsText(label) == advanced }, "\(step): \(label)")
        }
        if !advanced {
            for text in advancedHelp {
                #expect(!controls.containsText(text))
            }
            if step == .setup {
                for field in try #require(ShotPlan.catalog).fields
                    where [.production, .speed, .speedModifiers, .references, .blocking]
                    .contains(ShotFieldSection(id: field.id)) {
                    #expect(!controls.containsText(field.label), "\(field.id) visible in Setup")
                }
            }
        }
    }
}

private extension ShotControls {
    func requireHiddenSettings(on step: ShotStep) {
        for hidden in [
            "More generation settings",
            "Reference settings",
            "RefMod copies",
            "RefMod retention",
            "RefMods per beat",
            "Diffusion model",
            "Shared CRF",
            "Memory profile",
            "Frozen hand-over steps",
            "Guidance tau",
            "FETA gain ceiling",
            "Use Sol sparse attention",
            "INT8 backend mode",
        ] {
            #expect(!containsText(hidden), "\(hidden) appeared on \(step)")
        }
    }

    func requireInfo(_ help: String) async throws {
        #expect(!help.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        try await requireText(help)
        let icon = try #require(find(help))
        #expect(icon.accessibilityRole?() == .image)
        #expect(icon.accessibilityIdentifier?() == "shot-setting-info", "\(help) has no info icon")
        #expect(icon.accessibilityHelp?() == help)
    }

    func requireColumnFit(heading: String) throws {
        let element = try #require(find(heading)), frame = try #require(element.accessibilityFrame?())
        let window = try #require(host.window)
        let local = host.convert(window.convertFromScreen(frame), from: nil)
        func column(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView,
               scroll.convert(scroll.bounds, to: host).contains(CGPoint(x: local.midX, y: local.midY)) {
                return scroll
            }
            return view.subviews.lazy.compactMap { column(in: $0) }.first
        }
        let scroll = try #require(column(in: host))
        let clip = scroll.contentView
        #expect(
            clip.documentRect.height <= clip.bounds.height + 1,
            "\(heading) needs \(clip.documentRect.height) points in a \(clip.bounds.height)-point column"
        )
    }
}
